defmodule ActorBox.Conversations.Events do
  @moduledoc """
  A conversation's event history, as the Python server's `event_router.py`
  and `EventService` answer for it, without running the agent:

  - `GET /api/conversations/{id}/events/search`: a page of events in log
    order (`TIMESTAMP`) or reversed (`TIMESTAMP_DESC`), from `page_id` (an
    event id; an unknown or empty one starts over), filtered by `kind` (the
    class name or its module path), `source`, `body` (a case-insensitive
    substring of a message's text, extended content and reasoning) and
    `timestamp__gte` / `timestamp__lt` (compared as text with the events'
    naive local times; an aware filter is converted to local time first).
    Items are dumped without null fields; `next_page_id` is the id of the
    first match past `limit`. Unreadable files are skipped.
  - `GET .../events/count`: how many match the same filters.
  - `GET .../events/{event_id}`: one event, every field (404 `Not Found`).
  - `GET .../events` (a JSON array of ids in the body) and
    `POST .../events/batch`: each event or `null`.

  Events are read as the SDK's `EventLog` reads them (`ActorBox.Conversations.EventLog`)
  and validated and dumped through the event models generated from the SDK
  (`Event` in `priv/python/settings_models.json`). A reader (`api:read`)
  gets the state updates without the LLMs' `extra_headers`.

  Which log answers follows `get_event_service`: a reader, or any caller of
  an archived conversation, reads the saved log; a writer wakes the
  conversation (`ActorBox.Conversations.Lifecycle.with_woken/3`, which
  loads it under its lease) and reads the same files. The log is read
  without the state lock, as Python's `EventService` reads it: while a run
  is going (its step holding the lock through a long tool call) a writer
  only touches the loaded conversation, without waking it again.
  """

  alias ActorBox.{PyDatetime, PyJSON, Requests}
  alias ActorBox.Conversations.{API, EventLog, Lifecycle, Loaded, Run, Store}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model

  @sort_orders ~w(TIMESTAMP TIMESTAMP_DESC)
  @event_classes Map.new(Model.constants()["event_classes"].pairs)

  ## Routes

  @doc "`search_conversation_events`."
  def search(conversation_id, query_string, principal) do
    query = API.query(query_string)

    params = [
      conversation_id: API.uuid(conversation_id, ["path", "conversation_id"]),
      limit: limit_param(query),
      sort_order: enum_param(query, "sort_order", @sort_orders, "TIMESTAMP"),
      timestamp__gte: datetime_param(query, "timestamp__gte"),
      timestamp__lt: datetime_param(query, "timestamp__lt")
    ]

    with {:ok, p} <- API.collect(params),
         {:ok, source} <- open(p.conversation_id, principal) do
      filters = filters(query, p)

      {items, next} =
        page(source, last(query, "page_id"), p.limit, filters, p.sort_order == "TIMESTAMP_DESC")

      items =
        Enum.map(items, fn event ->
          event |> Model.dump(:redact, exclude_none: true) |> shown(principal)
        end)

      {:json, 200, PyJSON.object(items: items, next_page_id: next)}
    end
  end

  @doc "`count_conversation_events`."
  def count(conversation_id, query_string, principal) do
    query = API.query(query_string)

    params = [
      conversation_id: API.uuid(conversation_id, ["path", "conversation_id"]),
      timestamp__gte: datetime_param(query, "timestamp__gte"),
      timestamp__lt: datetime_param(query, "timestamp__lt")
    ]

    with {:ok, p} <- API.collect(params),
         {:ok, source} <- open(p.conversation_id, principal) do
      filters = filters(query, p)
      index = EventLog.index(source.conv_dir)

      count =
        if filters == %{},
          do: index.length,
          else:
            Enum.count(
              0..(index.length - 1)//1,
              &match?({:ok, _}, searchable(index, &1, filters))
            )

      {:json, 200, count}
    end
  end

  @doc "`get_conversation_event`."
  def get(conversation_id, event_id, principal) do
    with {:ok, hex} <- path_id(conversation_id),
         {:ok, source} <- open(hex, principal) do
      case lookup(EventLog.index(source.conv_dir), event_id) do
        nil -> {:json, 404, PyJSON.object(detail: "Not Found")}
        event -> {:json, 200, event |> Model.dump(:redact) |> client_action() |> shown(principal)}
      end
    end
  end

  # A client action as its generated model dumps in a response: unset
  # fields as null (search drops them, as exclude_none does).
  defp client_action(%Object{} = event) do
    case Object.get(event, "action") do
      %Object{} = action ->
        case Object.get(action, "kind") do
          "ClientAction_" <> _ = kind ->
            Object.put(event, "action", ActorBox.Conversations.ClientTools.complete(kind, action))

          _ ->
            event
        end

      _ ->
        event
    end
  end

  defp client_action(event), do: event

  @doc "`batch_get_conversation_events` and its `POST .../batch` alias."
  def batch(conversation_id, body, principal) do
    params = [
      conversation_id: API.uuid(conversation_id, ["path", "conversation_id"]),
      event_ids: ids_body(body)
    ]

    with {:ok, p} <- API.collect(params),
         {:ok, source} <- open(p.conversation_id, principal) do
      index = EventLog.index(source.conv_dir)

      events =
        Enum.map(p.event_ids, fn id ->
          case lookup(index, id) do
            nil -> nil
            event -> event |> Model.dump(:redact) |> client_action() |> shown(principal)
          end
        end)

      {:json, 200, events}
    end
  end

  ## The event service

  @doc """
  The log that answers for conversation `hex` (32 hex digits):
  `{:ok, %{dir:, hex:, conv_dir:, loaded:}}`, or the error answer
  (404 `Conversation not found: <id>`).
  """
  def open(hex, principal) do
    {dir, _cipher, catalog} = API.catalog()
    reader = principal != nil and principal.role == :read
    known = Map.has_key?(catalog.records, hex)

    not_found =
      {:json, 404, PyJSON.object(detail: "Conversation not found: #{Store.dashed(hex)}")}

    source = %{dir: dir, hex: hex, conv_dir: Path.join(dir, hex), loaded: false}

    cond do
      reader or (known and Store.archived?(dir, hex)) ->
        if known, do: {:ok, source}, else: not_found

      # A run going here holds the lease and keeps the conversation
      # loaded, and its step holds the state lock while its tools run (as
      # Python's does): the log is read without waiting for it, as
      # _search_events_sync reads the EventLog, the access touched as
      # _get_or_load_event_service touches a loaded service.
      known and Run.running?(source.conv_dir) and Loaded.touch(dir, hex) ->
        {:ok, %{source | loaded: true}}

      true ->
        case Lifecycle.with_woken(hex, fn _dir, _cipher, _entry -> :woken end, not_found) do
          :woken -> {:ok, %{source | loaded: true}}
          response -> response
        end
    end
  end

  @doc """
  Every searchable event of the log at `conv_dir` from dense index `from`
  (an integer, or nil for the natural start), forwards or backwards,
  matching `filters`: a lazy stream of `{index, event}`.
  """
  def scan(index, from, filters, reverse) do
    total = index.length
    start = from || if(reverse, do: total - 1, else: 0)
    range = if reverse, do: start..0//-1, else: start..(total - 1)//1

    range
    |> Stream.map(fn i -> {i, searchable(index, i, filters)} end)
    |> Stream.flat_map(fn
      {i, {:ok, event}} -> [{i, event}]
      _ -> []
    end)
  end

  # _search_events_sync: up to `limit` matches, and the id of the next one.
  defp page(source, page_id, limit, filters, reverse) do
    index = EventLog.index(source.conv_dir)
    from = if page_id in [nil, ""], do: nil, else: EventLog.index_of(index, page_id)

    matches = index |> scan(from, filters, reverse) |> Enum.take(limit + 1)
    {items, rest} = Enum.split(matches, limit)

    next =
      case rest do
        [{_i, event}] -> Model.get(event, "id")
        [] -> nil
      end

    {Enum.map(items, &elem(&1, 1)), next}
  end

  # _get_searchable_event plus _event_matches_filters: the event, unless
  # its file is unreadable (the log's stand-in) or a filter rejects it.
  defp searchable(index, i, filters) do
    case EventLog.event(index, i) do
      {:ok, event} -> if matches?(event, filters), do: {:ok, event}, else: :skip
      {:stand_in, _} -> :skip
    end
  end

  # get_event: by id; an unknown id is nil, an unreadable file its stand-in.
  defp lookup(index, id) do
    case EventLog.index_of(index, id) do
      nil -> nil
      i -> index |> EventLog.event(i) |> elem(1)
    end
  end

  ## Filters

  defp filters(query, p) do
    %{}
    |> put_some(:kind, last(query, "kind"))
    |> put_some(:source, last(query, "source"))
    |> put_some(:body, last(query, "body"))
    |> put_some(:gte, p.timestamp__gte && local_iso(p.timestamp__gte))
    |> put_some(:lt, p.timestamp__lt && local_iso(p.timestamp__lt))
  end

  defp put_some(map, _key, nil), do: map
  defp put_some(map, key, value), do: Map.put(map, key, value)

  @doc false
  def matches?(event, filters) do
    Enum.all?([:kind, :source, :gte, :lt, :body], fn key ->
      case Map.fetch(filters, key) do
        :error -> true
        {:ok, value} -> match_filter(key, value, event)
      end
    end)
  end

  defp match_filter(:kind, kind, event),
    do: kind == event.name or kind == Map.get(@event_classes, event.name)

  defp match_filter(:source, source, event), do: Model.get(event, "source") == source
  defp match_filter(:gte, gte, event), do: Model.get(event, "timestamp") >= gte
  defp match_filter(:lt, lt, event), do: Model.get(event, "timestamp") < lt

  # _event_matches_body: a MessageEvent's text, extended content and
  # reasoning, joined with spaces, lower-cased.
  defp match_filter(:body, body, %Model{name: "MessageEvent"} = event) do
    message = Model.get(event, "llm_message")

    parts =
      content_text(Model.get(message, "content")) ++
        content_text(Model.get(event, "extended_content"))

    parts =
      case Model.get(message, "reasoning_content") do
        text when text in [nil, ""] -> parts
        text -> parts ++ [text]
      end

    String.contains?(String.downcase(Enum.join(parts, " ")), String.downcase(body))
  end

  defp match_filter(:body, _body, _event), do: false

  # content_to_str
  defp content_text(items) do
    Enum.flat_map(items || [], fn
      %Model{name: "TextContent"} = item ->
        [Model.get(item, "text")]

      %Model{name: "ImageContent"} = item ->
        ["[Image: #{length(Model.get(item, "image_urls"))} URLs]"]

      _ ->
        []
    end)
  end

  @doc """
  `normalize_datetime_to_server_timezone(dt).isoformat()`: a validated
  datetime (its JSON text) as naive local time, `YYYY-MM-DDTHH:MM:SS` with
  microseconds when there are any.
  """
  def local_iso(text) do
    {naive, offset} = parse_validated(text)

    naive =
      case offset do
        nil ->
          naive

        minutes ->
          utc = NaiveDateTime.add(naive, -minutes * 60, :second)
          {micro, _} = utc.microsecond
          utc_erl = NaiveDateTime.to_erl(utc)

          :calendar.universal_time_to_local_time(utc_erl)
          |> NaiveDateTime.from_erl!({micro, 6})
      end

    {micro, _} = naive.microsecond
    base = naive |> NaiveDateTime.truncate(:second) |> NaiveDateTime.to_iso8601()
    if micro == 0, do: base, else: base <> "." <> String.pad_leading("#{micro}", 6, "0")
  end

  @validated ~r/\A(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{6})?)(Z|[+-]\d{2}:\d{2})?\z/

  defp parse_validated(text) do
    [_, base | zone] = Regex.run(@validated, text)
    naive = NaiveDateTime.from_iso8601!(base)
    naive = if naive.microsecond == {0, 0}, do: %{naive | microsecond: {0, 6}}, else: naive

    offset =
      case zone do
        [] ->
          nil

        ["Z"] ->
          0

        [<<sign, h::binary-2, ":", m::binary-2>>] ->
          (String.to_integer(h) * 60 + String.to_integer(m)) * if(sign == ?-, do: -1, else: 1)
      end

    {naive, offset}
  end

  ## The state snapshot

  @doc """
  The `full_state` `ConversationStateUpdateEvent` a subscriber gets first,
  and after a pause (`ConversationStateUpdateEvent.from_conversation_state`
  then `_without_skill_bodies`): the state dumped without nulls, its stats
  as snapshots, the agent's skills left out. Not logged.
  """
  def full_state(%Model{} = state) do
    value =
      state
      |> Model.dump(:redact, exclude_none: true)
      # The stats serializer's dict keeps its nulls (max_budget_per_task).
      |> Store.snapshot_stats()
      |> without_skills()

    EventLog.state_update("full_state", value)
  end

  defp without_skills(value) do
    with %Object{} = agent <- Object.get(value, "agent"),
         %Object{} = context <- Object.get(agent, "agent_context") do
      Object.put(
        value,
        "agent",
        Object.put(agent, "agent_context", Object.put(context, "skills", []))
      )
    else
      _ -> value
    end
  end

  ## Answers

  @doc """
  `hide_llm_headers` on an event's JSON, for a reader: a state update's
  value without `extra_headers` on its LLMs (a dict with `model` and
  `usage_id`); other events as they are.
  """
  def hide_llm_headers(%Object{} = event) do
    if Object.get(event, "kind") == "ConversationStateUpdateEvent" and
         Object.has_key?(event, "value"),
       do: Object.put(event, "value", without_llm_headers(Object.get(event, "value"))),
       else: event
  end

  def hide_llm_headers(event), do: event

  defp without_llm_headers(%Object{pairs: pairs} = data) do
    llm? = Object.has_key?(data, "model") and Object.has_key?(data, "usage_id")

    kept =
      for {k, v} <- pairs, not (llm? and k == "extra_headers"), do: {k, without_llm_headers(v)}

    %Object{pairs: kept}
  end

  defp without_llm_headers(list) when is_list(list), do: Enum.map(list, &without_llm_headers/1)
  defp without_llm_headers(value), do: value

  defp shown(event, principal) do
    if principal != nil and principal.role == :read, do: hide_llm_headers(event), else: event
  end

  ## Parameters

  defp last(query, name) do
    Enum.reduce(query, nil, fn {k, v}, found -> if k == name, do: v, else: found end)
  end

  defp path_id(conversation_id) do
    case API.uuid(conversation_id, ["path", "conversation_id"]) do
      {:ok, hex} -> {:ok, hex}
      {:error, errors} -> Requests.unprocessable(errors)
    end
  end

  defp error(type, loc, msg, input, ctx \\ nil) do
    pairs = [type: type, loc: loc, msg: msg, input: input]
    PyJSON.object(if ctx, do: pairs ++ [ctx: ctx], else: pairs)
  end

  # `int` with gt=0, le=100, default 100.
  @doc false
  def limit_param(query) do
    case last(query, "limit") do
      nil ->
        {:ok, 100}

      raw ->
        loc = ["query", "limit"]

        case ActorBox.Lax.int(raw) do
          {:ok, n} when n <= 0 ->
            {:error,
             [
               error(
                 "greater_than",
                 loc,
                 "Input should be greater than 0",
                 raw,
                 PyJSON.object(gt: 0)
               )
             ]}

          {:ok, n} when n > 100 ->
            {:error,
             [
               error(
                 "less_than_equal",
                 loc,
                 "Input should be less than or equal to 100",
                 raw,
                 PyJSON.object(le: 100)
               )
             ]}

          {:ok, n} ->
            {:ok, n}

          {:error, type, msg} ->
            {:error, [error(type, loc, msg, raw)]}
        end
    end
  end

  @doc false
  def enum_param(query, name, values, default) do
    case last(query, name) do
      nil ->
        {:ok, default}

      raw ->
        if raw in values do
          {:ok, raw}
        else
          {init, [final]} = Enum.split(Enum.map(values, &"'#{&1}'"), -1)
          expected = Enum.join(init, ", ") <> " or " <> final

          {:error,
           [
             error(
               "enum",
               ["query", name],
               "Input should be " <> expected,
               raw,
               PyJSON.object(expected: expected)
             )
           ]}
        end
    end
  end

  @doc false
  # `datetime | None`: the validated datetime as JSON text, or pydantic's error.
  def datetime_param(query, name) do
    case last(query, name) do
      nil ->
        {:ok, nil}

      raw ->
        case PyDatetime.parse(raw) do
          {:ok, text} ->
            {:ok, text}

          {:error, type, msg} ->
            reason =
              case String.split(msg, ", ", parts: 2) do
                [_, reason] -> reason
                _ -> nil
              end

            ctx = if reason, do: PyJSON.object(error: reason)
            {:error, [error(type, ["query", name], msg, raw, ctx)]}
        end
    end
  end

  # `event_ids: list[str]`, the whole body.
  def ids_body(nil), do: {:error, [error("missing", ["body"], "Field required", nil)]}

  def ids_body({:bytes, bytes}),
    do: {:error, [error("list_type", ["body"], "Input should be a valid list", bytes)]}

  def ids_body(list) when is_list(list) do
    errors =
      list
      |> Enum.with_index()
      |> Enum.reject(fn {v, _} -> is_binary(v) end)
      |> Enum.map(fn {v, i} ->
        error("string_type", ["body", i], "Input should be a valid string", v)
      end)

    if errors == [], do: {:ok, list}, else: {:error, errors}
  end

  def ids_body(other),
    do: {:error, [error("list_type", ["body"], "Input should be a valid list", other)]}
end
