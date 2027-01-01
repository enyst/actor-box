defmodule ActorBox.Conversations.EventLog do
  @moduledoc """
  A conversation's event log on disk, as the SDK's `EventLog`
  (`event_store.py`) keeps it in `<conversation>/events/`:

  - one file per event, `event-<index, 5+ digits>-<event id>.json`, the
    event's `model_dump_json(exclude_none=True)`, mode 0600;
  - `.eventlog-len-<N>.marker`, an empty file naming the log's length (the
    old marker is removed before an append, the new one written after);
  - `.eventlog.lock`, the `flock` every append holds.

  Appends here are the lifecycle's own events: a
  `ConversationStateUpdateEvent` when a field of the state changes, and the
  `PauseEvent` of an archive. Each gets a random id, a naive local
  timestamp (`datetime.now().isoformat()`) and its `parent_id` stamped as
  `ConversationState.append_event` stamps it: the active leaf, or
  `"__root__"` when there is none but the log is not empty.

  Reads give the events' JSON in index order, for the active branch and the
  agent's final response.
  """

  alias ActorBox.{FileLock, PyDatetime, PyJSON}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Conversations.Subscribers
  alias ActorBox.Settings.Model

  @name ~r/\Aevent-(\d{5,})-([0-9a-fA-F\-]{8,})\.json\z/
  @artifacts ["ConversationStateUpdateEvent", "ConversationErrorEvent"]
  @root "__root__"

  @doc "The events directory of a conversation folder."
  def dir(conv_dir), do: Path.join(conv_dir, "events")

  @doc "`[{index, id, file}]`, in index order."
  def files(conv_dir) do
    events = dir(conv_dir)

    case File.ls(events) do
      {:ok, names} ->
        for name <- names, [_, idx, id] <- [Regex.run(@name, name)] do
          {String.to_integer(idx), id, Path.join(events, name)}
        end
        |> Enum.sort()

      {:error, _} ->
        []
    end
  end

  @doc "Every event's JSON (an `Object`), in index order; unreadable files skipped."
  def read(conv_dir) do
    for {_idx, _id, path} <- files(conv_dir),
        {:ok, raw} <- [File.read(path)],
        {:ok, %Object{} = event} <- [PyJSON.decode(raw)],
        do: event
  end

  @doc """
  `_resolve_active_leaf`: the state's `leaf_event_id`, else (unless
  `head_is_empty`) the last event that is not a state update or error.
  """
  def active_leaf(events, leaf_event_id, head_is_empty) do
    cond do
      leaf_event_id != nil ->
        leaf_event_id

      head_is_empty ->
        nil

      true ->
        events
        |> Enum.reverse()
        |> Enum.find(&(Object.get(&1, "kind") not in @artifacts))
        |> then(&(&1 && Object.get(&1, "id")))
    end
  end

  @doc """
  `EventLog.path_to_root(leaf)`, root first: parents followed by id (an
  event without one, or whose parent is lost, chains to the one before it;
  `"__root__"` ends the branch). An unknown leaf gives `[]`.
  """
  def active_branch(events, leaf) do
    indexed = events |> Enum.with_index() |> Map.new(fn {e, i} -> {Object.get(e, "id"), i} end)
    array = List.to_tuple(events)
    walk(leaf, indexed, array, MapSet.new(), [])
  end

  defp walk(nil, _indexed, _array, _seen, acc), do: acc

  defp walk(id, indexed, array, seen, acc) do
    with false <- MapSet.member?(seen, id),
         {:ok, idx} <- Map.fetch(indexed, id) do
      event = elem(array, idx)

      parent =
        case Object.get(event, "parent_id") do
          @root -> nil
          nil when idx == 0 -> nil
          nil -> Object.get(elem(array, idx - 1), "id")
          parent -> if Map.has_key?(indexed, parent), do: parent, else: prev_id(array, idx)
        end

      walk(parent, indexed, array, MapSet.put(seen, id), [event | acc])
    else
      _ -> acc
    end
  end

  defp prev_id(_array, 0), do: nil
  defp prev_id(array, idx), do: Object.get(elem(array, idx - 1), "id")

  @doc """
  `get_agent_final_response(events)`: the message of the agent's last
  `FinishAction`, or the text of its last message, or `""`.
  """
  def final_response(branch) do
    branch
    |> Enum.reverse()
    |> Enum.reduce_while(false, fn event, empty_finish ->
      kind = Object.get(event, "kind")
      source = Object.get(event, "source")

      cond do
        kind == "ActionEvent" and source == "agent" and Object.get(event, "tool_name") == "finish" ->
          action = Object.get(event, "action")

          cond do
            empty_finish ->
              {:halt, ""}

            match?(%Object{}, action) and Object.get(action, "kind") == "FinishAction" ->
              case Object.get(action, "message") do
                message when is_binary(message) and message != "" -> {:halt, message}
                _ -> {:cont, true}
              end

            true ->
              {:halt, ""}
          end

        empty_finish and kind == "MessageEvent" and source == "user" ->
          {:halt, ""}

        kind == "MessageEvent" and source == "agent" ->
          {:halt, message_text(event)}

        true ->
          {:cont, empty_finish}
      end
    end)
    |> case do
      text when is_binary(text) -> text
      _ -> ""
    end
  end

  defp message_text(event) do
    content =
      case Object.get(event, "llm_message") do
        %Object{} = message -> Object.get(message, "content") || []
        _ -> []
      end

    content
    |> Enum.map(fn
      %Object{} = item ->
        case Object.get(item, "type") do
          "text" -> Object.get(item, "text") || ""
          "image" -> "[Image: #{length(Object.get(item, "image_urls") || [])} URLs]"
          _ -> ""
        end

      _ ->
        ""
    end)
    |> Enum.join()
  end

  @doc """
  `ConversationState.walk_back()`: the active branch, newest first, as a
  lazy stream of event JSON objects, so a caller that stops early reads
  only the files it walked past. The leaf is `_resolve_active_leaf`'s; a
  parent follows `_effective_parent_id` (`"__root__"` ends the branch, a
  missing or lost parent chains to the event before). An unknown leaf or a
  cycle ends the walk. A file that does not decode stands in as an event
  with no parent. With `until` (`walk_back(until=...)`), the walk ends at
  that event, or as soon as it is behind it; an `until` not in the log
  yields nothing.
  """
  def walk_back(conv_dir, leaf_event_id, head_is_empty, until \\ nil) do
    index = index(conv_dir)
    stop = if until, do: index_of(index, until), else: 0

    if until != nil and stop == nil,
      # An `until` missing from the log yields nothing.
      do: [],
      else: walk_from(index, leaf_event_id, head_is_empty, stop || 0)
  end

  defp walk_from(index, leaf_event_id, head_is_empty, stop) do
    leaf =
      cond do
        leaf_event_id != nil -> leaf_event_id
        head_is_empty -> nil
        true -> last_real(index, index.length - 1)
      end

    Stream.unfold({leaf, MapSet.new()}, fn
      {nil, _seen} ->
        nil

      {id, seen} ->
        # With `until`, the walk ends at it, or once it is behind it.
        with false <- MapSet.member?(seen, id),
             i when is_integer(i) and i >= stop <- index_of(index, id) do
          event = raw_at(index, i)
          {event, {effective_parent(index, i, event), MapSet.put(seen, id)}}
        else
          _ -> nil
        end
    end)
  end

  defp last_real(_index, i) when i < 0, do: nil

  defp last_real(index, i) do
    if Object.get(raw_at(index, i), "kind") in @artifacts,
      do: last_real(index, i - 1),
      else: id_at(index, i)
  end

  defp raw_at(index, i) do
    {_seq, _id, path} = elem(index.entries, i)

    with {:ok, raw} <- File.read(path),
         {:ok, %Object{} = event} <- PyJSON.decode(raw) do
      event
    else
      _ -> %Object{pairs: [{"kind", "ConversationErrorEvent"}]}
    end
  end

  defp effective_parent(index, i, event) do
    case Object.get(event, "parent_id") do
      @root ->
        nil

      parent when is_binary(parent) ->
        if Map.has_key?(index.ids, parent), do: parent, else: previous(index, i)

      _ ->
        previous(index, i)
    end
  end

  defp previous(_index, 0), do: nil
  defp previous(index, i), do: id_at(index, i - 1)

  ## Reading, as the SDK's EventLog reads

  defmodule Index do
    @moduledoc """
    The event files of a log as `EventLog._scan_and_build_index` finds them:
    every `event-<idx>-<id>.json` in on-disk order (a lost file leaves a
    hole in the on-disk indexes, which the dense index closes), and each id
    at its first dense index. An event's seq is its on-disk index.
    """
    defstruct entries: {}, ids: %{}, length: 0
  end

  @doc "The log's index (`EventLog(...)` opening the folder)."
  def index(conv_dir) do
    entries = files(conv_dir)

    ids =
      entries
      |> Enum.with_index()
      |> Enum.reduce(%{}, fn {{_seq, id, _path}, i}, acc -> Map.put_new(acc, id, i) end)

    %Index{entries: List.to_tuple(entries), ids: ids, length: length(entries)}
  end

  @doc "The dense index of `id`, or nil (`get_index`)."
  def index_of(%Index{ids: ids}, id), do: Map.get(ids, id)

  @doc "The seq (on-disk index) of the event at dense index `i` (`get_seq`)."
  def seq(%Index{entries: entries}, i), do: elem(elem(entries, i), 0)

  @doc "The id the file at dense index `i` is named after."
  def id_at(%Index{entries: entries}, i), do: elem(elem(entries, i), 1)

  @doc "The dense index of the first event whose seq is above `seq` (`index_after_seq`)."
  def index_after_seq(%Index{length: length} = index, seq) do
    Enum.find(0..(length - 1)//1, length, fn i -> seq(index, i) > seq end)
  end

  @doc """
  The event at dense index `i` as a validated `Event` model:
  `{:ok, event}`, or `{:stand_in, event}` for a file that is missing,
  empty, not UTF-8 or not a valid event: the log's `ConversationErrorEvent`
  (`UnreadableEventFile`) with the file's id, dated now.
  """
  def event(%Index{entries: entries}, i) do
    {_seq, id, path} = elem(entries, i)

    case event_at(id, path) do
      {:ok, %Model{} = event} -> {:ok, cached_value(event, path)}
      other -> other
    end
  end

  ## The log's event cache

  # EventLog._event_cache, for the one thing it changes: a state update
  # appended with a None value is served without `value` while its
  # conversation stays loaded; read again from disk (after a wake), the
  # field's default `{}` fills in.
  @none_values __MODULE__.NoneValues

  @doc false
  def init_cache do
    if :ets.whereis(@none_values) == :undefined,
      do: :ets.new(@none_values, [:set, :public, :named_table])

    :ok
  end

  @doc """
  Hold a user's reaction back (`_pending_reactions`, in memory while the
  conversation stays loaded: closing it forgets them, as Python's do).
  """
  def hold_reaction(conv_dir, event) do
    key = {Path.expand(conv_dir), :pending_reactions}

    held =
      case :ets.lookup(@none_values, key) do
        [{_, held}] -> held
        [] -> []
      end

    :ets.insert(@none_values, {key, held ++ [event]})
  end

  @doc "The held-back reactions, oldest first, without taking them."
  def held_reactions(conv_dir) do
    case :ets.lookup(@none_values, {Path.expand(conv_dir), :pending_reactions}) do
      [{_, held}] -> held
      [] -> []
    end
  end

  @doc "Take the held-back reactions."
  def take_reactions(conv_dir) do
    held = held_reactions(conv_dir)
    :ets.delete(@none_values, {Path.expand(conv_dir), :pending_reactions})
    held
  end

  @doc "Forget the cache of a conversation (`:all`: of every one)."
  def forget(:all) do
    for [conv_dir] <- :ets.match(@none_values, {{:activity_hold, :"$1"}, :_}),
        do: release_hold(conv_dir)

    :ets.delete_all_objects(@none_values)
  end

  def forget(conv_dir) do
    conv_dir = Path.expand(conv_dir)
    :ets.match_delete(@none_values, {{conv_dir, :_}, :_})
    :ets.delete(@none_values, {:activity, conv_dir})
    :ets.delete(@none_values, {:stream_signal, conv_dir})
  end

  @doc """
  `_EventSubscriber`: an event other than a state update sets the loaded
  conversation's `updated_at` to now, in memory; `meta.json` gets it with
  the next save (at the latest when the conversation is closed). `stored`
  with that time, if it is the later one.
  """
  def with_activity(conv_dir, stored), do: at_activity(stored, activity(conv_dir))

  @doc "`stored` with `updated_at` moved on to `ns`, if that is later (nil: as it is)."
  def at_activity(%Model{} = stored, ns) when is_integer(ns) do
    current = Model.get(stored, "updated_at")

    if current == nil or div(ns, 1000) > PyDatetime.sort_key(current),
      do: Model.put(stored, "updated_at", PyDatetime.from_ns(ns)),
      else: stored
  end

  def at_activity(stored, _ns), do: stored

  @doc "The activity time not saved to `meta.json` yet (ns), or nil."
  def activity(conv_dir) do
    case :ets.lookup(@none_values, {:activity, Path.expand(conv_dir)}) do
      [{_, ns}] -> ns
      [] -> nil
    end
  end

  @doc """
  `_signal_stream_activity`: streamed text marks the idle clock at most
  every ACTIVITY_SIGNAL_INTERVAL (30 s) per loaded conversation; the
  first chunk since it was loaded always does.
  """
  def stream_activity(conv_dir) do
    key = {:stream_signal, Path.expand(conv_dir)}
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@none_values, key) do
      [{_, last}] when now - last < 30_000 ->
        :ok

      _ ->
        :ets.insert(@none_values, {key, now})
        ActorBox.IdleClock.mark()
    end
  end

  @doc "`meta.json` was saved (with the in-memory `updated_at`)."
  def activity_saved(conv_dir) do
    if :ets.whereis(@none_values) != :undefined,
      do: :ets.delete(@none_values, {:activity, Path.expand(conv_dir)})

    :ok
  end

  # The catalog's record shares the loaded metadata in Python (detail,
  # batch and search read the live `updated_at`), so it moves too.
  defp remember_activity(conv_dir, event) do
    if Object.get(event, "kind") != "ConversationStateUpdateEvent" do
      :ets.insert(@none_values, {{:activity, Path.expand(conv_dir)}, System.os_time(:nanosecond)})
      ActorBox.IdleClock.mark()
      hold(conv_dir)

      ActorBox.Conversations.Catalog.update(
        Path.dirname(conv_dir),
        Path.basename(conv_dir),
        fn r ->
          %{r | stored: with_activity(conv_dir, r.stored), cache: nil}
        end
      )
    end
  end

  # Python holds a conversation's lease for as long as it is loaded
  # (EventService.start claims it), so no other server writes to it, or
  # takes it over while this one has an `updated_at` to save. So does
  # actor-box: from its creation or wake (`Loaded.put/3`) until it is
  # closed (`release_hold/1`, after the close-time save), renewed
  # meanwhile by `Loaded` (`held/0`).
  @doc """
  Hold `conv_dir`'s lease while it is loaded, once (`release_hold/1` gives
  it back): `:ok`, or `:held` when another server owns it.
  """
  def hold(conv_dir) do
    key = {:activity_hold, Path.expand(conv_dir)}

    cond do
      :ets.whereis(@none_values) == :undefined ->
        :ok

      :ets.insert_new(@none_values, {key, true}) ->
        case ActorBox.Conversations.Lease.hold(conv_dir) do
          :ok ->
            :ok

          :held ->
            :ets.delete(@none_values, key)
            :held
        end

      # Held already.
      true ->
        :ok
    end
  end

  @doc "Give back the lease held for `conv_dir`'s unsaved activity, if any."
  def release_hold(conv_dir) do
    if :ets.whereis(@none_values) != :undefined and
         :ets.take(@none_values, {:activity_hold, Path.expand(conv_dir)}) != [],
       do: ActorBox.Conversations.Lease.unhold(conv_dir)

    :ok
  end

  @doc "The conversation folders whose lease is held for their activity."
  def held do
    for [conv_dir] <- :ets.match(@none_values, {{:activity_hold, :"$1"}, :_}), do: conv_dir
  end

  defp remember_none(conv_dir, event) do
    if Object.get(event, "kind") == "ConversationStateUpdateEvent" and
         not Object.has_key?(event, "value"),
       do: :ets.insert(@none_values, {{Path.expand(conv_dir), Object.get(event, "id")}, true})
  end

  @doc """
  Routing chose `route` on the router that the agent update `event_id`
  holds: while the conversation stays loaded, that event's agent shows it
  as `last_selected_route_name` (the cached event shares the object).
  """
  def route_chosen(conv_dir, event_id, route),
    do: :ets.insert(@none_values, {{Path.expand(conv_dir), {:route, event_id}}, route})

  defp cached_value(event, path) do
    conv_dir = path |> Path.dirname() |> Path.dirname() |> Path.expand()
    id = Model.get(event, "id")

    cond do
      event.name != "ConversationStateUpdateEvent" ->
        event

      :ets.member(@none_values, {conv_dir, id}) ->
        Model.put(event, "value", nil)

      true ->
        case :ets.lookup(@none_values, {conv_dir, {:route, id}}) do
          [{_, route}] -> Model.put(event, "value", with_route(Model.get(event, "value"), route))
          [] -> event
        end
    end
  end

  defp with_route(%Object{} = agent, route) do
    case Object.get(agent, "llm") do
      %Object{pairs: pairs} = llm ->
        pairs = Enum.reject(pairs, fn {k, _} -> k == "last_selected_route_name" end)

        {before, rest} =
          case Enum.find_index(pairs, fn {k, _} -> k == "selection" end) do
            nil -> {pairs, []}
            i -> Enum.split(pairs, i + 1)
          end

        Object.put(agent, "llm", %{
          llm
          | pairs: before ++ [{"last_selected_route_name", route}] ++ rest
        })

      _ ->
        agent
    end
  end

  defp with_route(value, _route), do: value

  defp event_at(id, path) do
    reason =
      case File.read(path) do
        {:ok, ""} ->
          "empty"

        {:ok, bytes} ->
          if String.valid?(bytes), do: parse(bytes), else: "not UTF-8"

        {:error, _} ->
          "missing"
      end

    case reason do
      %Model{} = event -> {:ok, event}
      reason -> {:stand_in, stand_in(id, path, reason)}
    end
  end

  # Event.model_validate_json(text): the model, or the reason the log gives
  # for a file it cannot read, from pydantic's first error.
  defp parse(text) do
    case PyJSON.decode(text) do
      {:ok, data} ->
        case Model.validate("Event", data) do
          {:ok, event} ->
            event

          {:error, {:validation, [first | _]}} ->
            "unreadable (#{first.msg})"

          {:error, _} ->
            "unreadable (invalid event)"
        end

      {:error, _} ->
        "unreadable (Invalid JSON: #{json_error(text)})"
    end
  end

  # serde_json's message for the usual damage, a file cut short: EOF while
  # parsing whatever was open, at the last line and column.
  defp json_error(text) do
    lines = String.split(text, "\n")
    line = length(lines)
    column = lines |> List.last() |> String.length()
    trimmed = String.trim_trailing(text)

    what =
      cond do
        open_string?(trimmed) ->
          "a string"

        String.ends_with?(trimmed, [":", ",", "["]) and not String.ends_with?(trimmed, "{") ->
          "a value"

        String.ends_with?(trimmed, "{") ->
          "an object"

        true ->
          "a value"
      end

    "EOF while parsing #{what} at line #{line} column #{column}"
  end

  defp open_string?(text) do
    text
    |> String.replace(~r/\\./s, "")
    |> String.graphemes()
    |> Enum.count(&(&1 == "\""))
    |> rem(2) == 1
  end

  defp stand_in(id, path, reason) do
    {:ok, event} =
      Model.validate(
        "Event",
        PyJSON.object(
          id: id,
          timestamp: timestamp(),
          source: "environment",
          code: "UnreadableEventFile",
          detail: "Event file #{Path.basename(path)} is #{reason}; its event is lost.",
          classification:
            PyJSON.object(kind: "unknown", retryable: false, user_action: "none", error_id: nil),
          kind: "ConversationErrorEvent"
        )
      )

    event
  end

  ## Appending

  @doc "A `ConversationStateUpdateEvent` for `key` (a null value is left out)."
  def state_update(key, value) do
    pairs = [id: uuid4(), timestamp: timestamp(), source: "environment", key: key]
    pairs = if value == nil, do: pairs, else: pairs ++ [value: value]
    PyJSON.object(pairs ++ [kind: "ConversationStateUpdateEvent"])
  end

  @doc "A `PauseEvent` from the user."
  def pause_event,
    do: PyJSON.object(id: uuid4(), timestamp: timestamp(), source: "user", kind: "PauseEvent")

  @doc """
  Append `event` (an `Object` without `parent_id`), its parent stamped from
  the state's leaf (`leaf_event_id`, `head_is_empty`). Returns the event as
  written.
  """
  def append(conv_dir, event, leaf_event_id, head_is_empty) do
    events_dir = dir(conv_dir)
    File.mkdir_p!(events_dir)

    FileLock.with_lock(Path.join(events_dir, ".eventlog.lock"), fn ->
      files = files(conv_dir)
      length = length(files)
      next_idx = if files == [], do: 0, else: (files |> List.last() |> elem(0)) + 1

      parent =
        case active_leaf(
               if(leaf_event_id, do: [], else: read(conv_dir)),
               leaf_event_id,
               head_is_empty
             ) do
          nil when length > 0 -> @root
          leaf -> leaf
        end

      event = if Object.has_key?(event, "parent_id"), do: event, else: stamp(event, parent)
      id = Object.get(event, "id")
      File.rm(marker(events_dir, length))

      name = "event-" <> String.pad_leading(Integer.to_string(next_idx), 5, "0") <> "-#{id}.json"
      :ok = FileLock.atomic_write(Path.join(events_dir, name), PyJSON.encode_pydantic!(event))
      FileLock.atomic_write(marker(events_dir, length + 1), "")
      remember_none(conv_dir, event)
      remember_activity(conv_dir, event)
      Subscribers.publish(conv_dir, next_idx, event)
      ActorBox.Inbox.Outcome.observe(conv_dir, event)
      event
    end)
  end

  @doc """
  A fork's copy of `events` (from the log of `source`, all of them or a
  branch) written to a new conversation's empty log in order
  (`_copy_event_for_fork`): an event whose parent's file is lost from the
  source links to the event before it there, as the branch walk bridges.
  """
  def copy_into(conv_dir, events, source) do
    events_dir = dir(conv_dir)
    File.mkdir_p!(events_dir)
    ids = MapSet.new(source, &Object.get(&1, "id"))
    array = List.to_tuple(source)
    positions = source |> Enum.with_index() |> Map.new(fn {e, i} -> {Object.get(e, "id"), i} end)

    FileLock.with_lock(Path.join(events_dir, ".eventlog.lock"), fn ->
      events
      |> Enum.with_index()
      |> Enum.each(fn {event, i} ->
        parent = Object.get(event, "parent_id")

        event =
          if parent in [nil, @root] or MapSet.member?(ids, parent),
            do: event,
            else:
              Object.put(
                event,
                "parent_id",
                prev_id(array, Map.fetch!(positions, Object.get(event, "id")))
              )

        id = Object.get(event, "id")
        name = "event-" <> String.pad_leading(Integer.to_string(i), 5, "0") <> "-#{id}.json"
        :ok = FileLock.atomic_write(Path.join(events_dir, name), PyJSON.encode_pydantic!(event))
        remember_none(conv_dir, event)
      end)

      if events != [], do: FileLock.atomic_write(marker(events_dir, length(events)), "")
    end)

    :ok
  end

  @doc """
  `event` stamped now with the parent `append/4` would give it (an event
  whose hooks write events before it): `append/4` keeps a stamped parent.
  """
  def prestamp(conv_dir, event, leaf_event_id, head_is_empty) do
    length = length(files(conv_dir))

    parent =
      case active_leaf(
             if(leaf_event_id, do: [], else: read(conv_dir)),
             leaf_event_id,
             head_is_empty
           ) do
        nil when length > 0 -> @root
        leaf -> leaf
      end

    stamp(event, parent)
  end

  # parent_id goes after source, where the Event model declares it.
  defp stamp(event, nil), do: event

  defp stamp(%Object{pairs: pairs}, parent) do
    {before, rest} = Enum.split_while(pairs, fn {k, _} -> k != "source" end)
    [source | after_source] = rest
    %Object{pairs: before ++ [source, {"parent_id", parent}] ++ after_source}
  end

  defp marker(events_dir, length), do: Path.join(events_dir, ".eventlog-len-#{length}.marker")

  @doc "A random UUID, dashed (`str(uuid.uuid4())`)."
  def uuid4, do: ActorBox.Wire.uuid4()

  @doc "`datetime.now().isoformat()`: local time, no zone, microseconds unless 0."
  def timestamp do
    utc = DateTime.utc_now()
    local = :calendar.local_time()

    offset =
      :calendar.datetime_to_gregorian_seconds(local) -
        :calendar.datetime_to_gregorian_seconds(:calendar.universal_time())

    dt = DateTime.add(utc, round(offset / 60) * 60, :second)
    {micro, _} = utc.microsecond
    naive = %{DateTime.to_naive(dt) | microsecond: {micro, 6}}
    text = NaiveDateTime.to_iso8601(naive)
    if micro == 0, do: String.replace_suffix(text, ".000000", ""), else: text
  end
end
