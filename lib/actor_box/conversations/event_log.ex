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

  alias ActorBox.{FileLock, PyJSON}
  alias ActorBox.PyJSON.Object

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

      event = stamp(event, parent)
      id = Object.get(event, "id")
      File.rm(marker(events_dir, length))

      name = "event-" <> String.pad_leading(Integer.to_string(next_idx), 5, "0") <> "-#{id}.json"
      :ok = FileLock.atomic_write(Path.join(events_dir, name), PyJSON.encode!(event))
      FileLock.atomic_write(marker(events_dir, length + 1), "")
      event
    end)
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
