defmodule ActorBox.Conversations.API do
  @moduledoc """
  The read routes of the Python server's `conversation_router.py`, with
  `ConversationService`'s catalog logic behind them:

  - `GET /api/conversations/search`: a `ConversationPage`, sorted by
    creation or update time (a naive time read as UTC), filtered by status
    and archive state, paged by `limit` and `page_id` (the hex id of the
    first conversation of the page; an unknown one starts over). Without a
    status filter, unreadable conversations are listed in `broken_items`
    and count against the limit.
  - `GET /api/conversations/count`: how many, with the same filters.
  - `GET /api/conversations?ids=...`: up to 99, `null` for an unknown or
    unreadable one.
  - `GET /api/conversations/{conversation_id}`: one, or 404.

  Query and path parameters are validated as FastAPI does, every error in
  one 422 in parameter order. Skills are trimmed unless `include_skills`;
  a reader (`api:read`) gets every LLM without `extra_headers`. Every item
  carries its `runtime_info` (local runtime: available, or missing once
  archived).
  """

  alias ActorBox.{Lax, PyJSON, Requests}
  alias ActorBox.Conversations.{Catalog, Store}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model

  @sort_orders ~w(CREATED_AT UPDATED_AT CREATED_AT_DESC UPDATED_AT_DESC)
  @max_ids 99

  ## Routes

  @doc "`search_conversations`."
  def search(query_string, principal) do
    query = query(query_string)

    params = [
      limit: int_param(query, "limit", 100),
      status: enum_param(query, "status", Store.statuses(), nil),
      sort_order: enum_param(query, "sort_order", @sort_orders, "CREATED_AT_DESC"),
      include_skills: bool_param(query, "include_skills", false),
      archived: bool_param(query, "archived", nil)
    ]

    with {:ok, p} <- collect(params) do
      page = search_page(last(query, "page_id"), p.limit, p.status, p.sort_order, p.archived)
      items = Enum.map(page.items, &render(&1, p.include_skills, principal, page.dir))

      {:json, 200,
       PyJSON.object(
         items: items,
         next_page_id: page.next_page_id,
         broken_items: Enum.map(page.broken, &broken_json/1)
       )}
    end
  end

  @doc "`count_conversations`."
  def count(query_string) do
    query = query(query_string)

    params = [
      status: enum_param(query, "status", Store.statuses(), nil),
      archived: bool_param(query, "archived", nil)
    ]

    with {:ok, p} <- collect(params) do
      {dir, _cipher, catalog} = catalog()

      ids =
        if p.status == nil do
          catalog.order ++
            for(b <- catalog.broken, not Map.has_key?(catalog.records, b.id), do: b.id)
        else
          catalog = refresh_statuses(dir, catalog)
          Enum.filter(catalog.order, &(catalog.records[&1].status == p.status))
        end

      ids = if p.archived == nil, do: ids, else: archived_filter(ids, dir, p.archived)
      {:json, 200, length(ids)}
    end
  end

  @doc "`batch_get_conversations`."
  def batch(query_string, principal) do
    query = query(query_string)

    params = [
      ids: ids_param(query),
      include_skills: bool_param(query, "include_skills", false)
    ]

    with {:ok, p} <- collect(params) do
      {dir, cipher, catalog} = catalog()
      children = children_index(catalog)

      body =
        Enum.map(p.ids, fn id ->
          case get_info(dir, cipher, catalog, id, children) do
            nil -> nil
            info -> render(info, p.include_skills, principal, dir)
          end
        end)

      {:json, 200, body}
    end
  end

  @doc "`get_conversation`."
  def get(conversation_id, query_string, principal) do
    query = query(query_string)

    params = [
      conversation_id: uuid(conversation_id, ["path", "conversation_id"]),
      include_skills: bool_param(query, "include_skills", false)
    ]

    with {:ok, p} <- collect(params) do
      {dir, cipher, catalog} = catalog()

      case get_info(dir, cipher, catalog, p.conversation_id, children_index(catalog)) do
        nil -> {:json, 404, %{detail: "Not Found"}}
        info -> {:json, 200, render(info, p.include_skills, principal, dir)}
      end
    end
  end

  ## The service

  @doc false
  def catalog do
    dir = Store.dir()
    cipher = Store.cipher()
    {dir, cipher, Catalog.get(dir, cipher)}
  end

  defp search_page(page_id, limit, status, sort_order, archived) do
    {dir, cipher, catalog} = catalog()
    catalog = if status, do: refresh_statuses(dir, catalog), else: catalog

    entries =
      for id <- catalog.order,
          record = catalog.records[id],
          status == nil or record.status == status,
          do: {id, {:record, record}}

    entries =
      if status == nil,
        do:
          entries ++
            for(
              b <- catalog.broken,
              not Map.has_key?(catalog.records, b.id),
              do: {b.id, {:broken, b}}
            ),
        else: entries

    entries =
      if archived == nil do
        entries
      else
        keep = MapSet.new(archived_filter(Enum.map(entries, &elem(&1, 0)), dir, archived))
        Enum.filter(entries, &MapSet.member?(keep, elem(&1, 0)))
      end

    field = if sort_order in ~w(CREATED_AT CREATED_AT_DESC), do: :created_at, else: :updated_at
    direction = if sort_order in ~w(CREATED_AT_DESC UPDATED_AT_DESC), do: :desc, else: :asc
    entries = Enum.sort_by(entries, &timestamp(&1, field), direction)

    start =
      if page_id in [nil, ""],
        do: 0,
        else: Enum.find_index(entries, fn {id, _} -> id == page_id end) || 0

    children = children_index(catalog)

    {items, broken, next} =
      entries
      |> Enum.drop(start)
      |> Enum.reduce_while({[], [], nil}, fn {id, entry}, {items, broken, nil} ->
        if length(items) + length(broken) >= limit do
          {:halt, {items, broken, id}}
        else
          case entry do
            {:broken, b} ->
              {:cont, {items, [b | broken], nil}}

            {:record, record} ->
              case catalog_item(dir, cipher, record, children) do
                {:info, info} -> {:cont, {[info | items], broken, nil}}
                {:broken, b} when status == nil -> {:cont, {items, [b | broken], nil}}
                {:broken, _} -> {:cont, {items, broken, nil}}
              end
          end
        end
      end)

    %{dir: dir, items: Enum.reverse(items), broken: Enum.reverse(broken), next_page_id: next}
  end

  defp timestamp({_id, {:record, record}}, field),
    do: record.stored |> Model.get(to_string(field)) |> ActorBox.PyDatetime.sort_key()

  defp timestamp({_id, {:broken, b}}, field),
    do: b |> Map.fetch!(field) |> ActorBox.PyDatetime.sort_key()

  defp archived_filter(ids, dir, archived),
    do: Enum.filter(ids, &(Store.archived?(dir, &1) == archived))

  # _children_index: parent id -> child ids (dashed), in catalog order.
  @doc false
  def children_index(catalog) do
    Enum.reduce(Enum.reverse(catalog.order), %{}, fn id, index ->
      case Model.get(catalog.records[id].stored, "parent_conversation_id") do
        nil ->
          index

        parent ->
          Map.update(index, Store.hex(parent), [Store.dashed(id)], &[Store.dashed(id) | &1])
      end
    end)
  end

  @doc false
  def get_info(dir, cipher, catalog, id),
    do: get_info(dir, cipher, catalog, id, children_index(catalog))

  defp get_info(dir, cipher, catalog, id, children) do
    case Map.fetch(catalog.records, id) do
      {:ok, record} ->
        case catalog_item(dir, cipher, record, children) do
          {:info, info} -> info
          {:broken, _} -> nil
        end

      :error ->
        nil
    end
  end

  # _catalog_item / _conversation_info: the cached ConversationInfo while
  # the state's signature is unchanged, else composed again and cached; a
  # state that cannot be composed is a broken item.
  @doc false
  def catalog_item(dir, cipher, record, children) do
    id = record.id
    children = Map.get(children, id, [])
    signature = Store.state_signature(Path.join([dir, id, "base_state.json"]))

    if record.cache != nil and signature == record.signature do
      {:info, Model.put(record.cache, "sub_conversation_ids", children)}
    else
      case Store.info(dir, record, children, cipher) do
        %Model{} = info ->
          # Not over a record a write has replaced meanwhile (a new title):
          # this answer was composed from the older metadata.
          Catalog.update(dir, id, fn r ->
            if r.stored == record.stored,
              do: %{
                r
                | signature: signature,
                  cache: info,
                  status: Model.get(info, "execution_status")
              },
              else: r
          end)

          {:info, info}

        _ ->
          {:broken, broken_state(record)}
      end
    end
  end

  defp broken_state(record) do
    stored = record.stored

    %{
      id: record.id,
      title: Model.get(stored, "title"),
      created_at: Model.get(stored, "created_at"),
      updated_at: Model.get(stored, "updated_at"),
      tags: Model.get(stored, "tags"),
      reason: "state"
    }
  end

  # _refresh_execution_statuses: re-read the status of each state whose
  # signature changed (or was never verified); a changed state also drops
  # its cached ConversationInfo.
  @doc """
  `list_cataloged_conversations`: the catalog with refreshed execution
  statuses (as the status-filtered search reads it), as `{dir, cipher,
  catalog}`.
  """
  def cataloged do
    {dir, cipher, catalog} = catalog()
    {dir, cipher, refresh_statuses(dir, catalog)}
  end

  defp refresh_statuses(dir, catalog) do
    records =
      Map.new(catalog.records, fn {id, record} ->
        signature = Store.state_signature(Path.join([dir, id, "base_state.json"]))

        record =
          cond do
            signature != nil and signature == record.signature ->
              record

            signature == nil ->
              %{record | signature: nil, cache: nil}

            true ->
              case Store.read_status(Path.join([dir, id, "base_state.json"])) do
                nil -> %{record | signature: nil, cache: nil}
                status -> %{record | status: status, signature: signature, cache: nil}
              end
          end

        old = catalog.records[id]

        if record != old,
          do: Catalog.update(dir, id, &if(&1.stored == old.stored, do: record, else: &1))

        {id, record}
      end)

    %{catalog | records: records}
  end

  ## Rendering

  defp render(info, include_skills, principal, dir) do
    info = if include_skills, do: info, else: Store.trim_skills(info)
    info = if principal && principal.role == :read, do: Store.hide_llm_headers(info), else: info
    id = info |> Model.get("id") |> Store.hex()

    runtime =
      if Store.archived?(dir, id),
        do: PyJSON.object(runtime_status: "missing", can_resume: false, runtime_error: nil),
        else: PyJSON.object(runtime_status: "available", can_resume: true, runtime_error: nil)

    info |> Model.put("runtime_info", runtime) |> Model.dump(:redact, by_alias: true)
  end

  defp broken_json(b) do
    PyJSON.object(
      id: Store.dashed(b.id),
      title: b.title,
      created_at: b.created_at,
      updated_at: b.updated_at,
      tags: b.tags || %Object{},
      reason: b.reason
    )
  end

  ## Parameters, as FastAPI validates them

  # Starlette's query parameters: parse_qsl(keep_blank_values=True), text
  # decoded with errors="replace"; a scalar parameter takes the last value.
  @doc false
  def query(query_string) do
    query_string
    |> URI.query_decoder(:www_form)
    |> Enum.map(fn {k, v} -> {String.replace_invalid(k), String.replace_invalid(v)} end)
  end

  @doc false
  def last(query, name) do
    Enum.reduce(query, nil, fn {k, v}, found -> if k == name, do: v, else: found end)
  end

  @doc false
  def collect(params) do
    case Enum.flat_map(params, fn {_, result} -> errors(result) end) do
      [] -> {:ok, Map.new(params, fn {k, {:ok, v}} -> {k, v} end)}
      errors -> {:error, Requests.unprocessable(errors)}
    end
  end

  defp errors({:ok, _}), do: []
  defp errors({:error, errors}), do: errors

  defp error(type, loc, msg, input, ctx \\ nil) do
    pairs = [type: type, loc: loc, msg: msg, input: input]
    PyJSON.object(if ctx, do: pairs ++ [ctx: ctx], else: pairs)
  end

  # `int` with gt=0, le=100.
  @doc false
  def int_param(query, name, default) do
    case last(query, name) do
      nil ->
        {:ok, default}

      raw ->
        loc = ["query", name]

        case Lax.int(raw) do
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
  def bool_param(query, name, default) do
    case last(query, name) do
      nil ->
        {:ok, default}

      raw ->
        case Lax.bool(raw) do
          {:ok, value} -> {:ok, value}
          {:error, type, msg} -> {:error, [error(type, ["query", name], msg, raw)]}
        end
    end
  end

  # `list[UUID]` with max_length=99: required; too many is the only error
  # then; otherwise each bad item at its index.
  defp ids_param(query) do
    values = for {"ids", v} <- query, do: v

    cond do
      values == [] ->
        {:error, [error("missing", ["query", "ids"], "Field required", nil)]}

      length(values) > @max_ids ->
        {:error,
         [
           error(
             "too_long",
             ["query", "ids"],
             "List should have at most #{@max_ids} items after validation, not #{length(values)}",
             values,
             PyJSON.object(
               field_type: "List",
               max_length: @max_ids,
               actual_length: length(values)
             )
           )
         ]}

      true ->
        results =
          values
          |> Enum.with_index()
          |> Enum.map(fn {v, i} -> uuid(v, ["query", "ids", i]) end)

        case Enum.flat_map(results, &errors/1) do
          [] -> {:ok, Enum.map(results, fn {:ok, id} -> id end)}
          errors -> {:error, errors}
        end
    end
  end

  # A UUID as pydantic parses it, as 32 lower-case hex digits.
  @doc false
  def uuid(raw, loc) do
    case Model.parse_uuid(raw) do
      {:ok, hex} ->
        {:ok, hex}

      {:error, reason} ->
        {:error,
         [
           error(
             "uuid_parsing",
             loc,
             "Input should be a valid UUID, " <> reason,
             raw,
             PyJSON.object(error: reason)
           )
         ]}
    end
  end
end
