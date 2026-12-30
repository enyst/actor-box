defmodule ActorBox.Sockets.ConversationSocket do
  @moduledoc """
  A conversation's event sockets, once authenticated, as the Python server
  serves them:

    * `/sockets/events/{id}` (`sockets.py`, the legacy socket): the
      `full_state` snapshot first, then the replay (`resend_mode=all`, or
      `since` with `after_timestamp`: events at or after it in naive local
      time; the deprecated `resend_all=true` is `all`), then every event the
      conversation logs, as the events' JSON without nulls. An event already
      replayed is not sent again.
    * `/sockets/session/{id}` (`session_socket.py`): a `sync` frame
      (`from_seq`, the client's `after_seq`; `through_seq`, the last seq on
      disk), `durable` frames for every logged event after `after_seq`
      (unreadable files as their `UnreadableEventFile` stand-ins), the
      snapshot as a `transient` frame, then live `durable` frames (one at or
      below `through_seq` is not sent again).

  A writer wakes the conversation (`Lifecycle.with_woken/3`); a reader is
  served only while it is loaded (1013 `conversation_not_running`) and gets
  the state updates without the LLMs' `extra_headers`. Unknown closes with
  4004 `Conversation not found`, archived with 4010 `Conversation
  archived`; archiving while subscribed sends the pause, a new snapshot and
  4010, deleting closes with 4004 `Conversation deleted`
  (`ActorBox.Conversations.Subscribers`).

  The session socket's writer reads the client's frames from the start
  (`early/3`), while the snapshot waits for the state lock a running
  step holds; a message sent meanwhile is parked for the step to save
  when it ends (`Run.park_message/3`), and events come buffered until the
  snapshot is sent (`go_live/3`). The events socket reads only once
  subscribed, as `sockets.py` does.

  Inbound frames: a redundant auth frame is ignored. Anything else is a
  write: a reader is refused (`Forbidden`), as in Python. A writer's frame
  is validated as a `Message` and delivered with a run, as
  `send_message(message, run=True)` (`ActorBox.Conversations.Run`). Errors
  come back as a `ServerErrorEvent` on the events socket, an `error` frame
  on the session socket: pydantic's `ValidationError` text, or
  `NotImplementedError` for what the run cannot do yet (nothing logged).
  """

  alias ActorBox.{Access, Auth, Config, Lax, PyDatetime, PyErrors, PyJSON, Wire}
  alias ActorBox.Conversations.{API, Events, EventLog, Lifecycle, Loaded, Run, Store}
  alias ActorBox.Conversations.Subscribers
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model

  @events "/sockets/events/{conversation_id}"
  @session "/sockets/session/{conversation_id}"

  @doc "Whether `route` is a conversation socket."
  def route?(%{path: path}), do: path in [@events, @session]

  @doc """
  The socket's query parameters, validated as FastAPI validates them before
  the handler runs: `{:ok, options}`, or `:error` (Python closes with 1008
  before accepting, which a server sends as an HTTP 403).
  """
  def query(%{path: @events}, query_string) do
    query = API.query(query_string)

    with {:ok, mode} <- one_of(last(query, "resend_mode"), ["all", "since"]),
         {:ok, after_ts} <- datetime(last(query, "after_timestamp")),
         {:ok, resend_all} <- bool(last(query, "resend_all")) do
      {:ok, %{resend_mode: mode, after_timestamp: after_ts, resend_all: resend_all}}
    end
  end

  def query(%{path: @session}, query_string) do
    case last(API.query(query_string), "after_seq") do
      nil ->
        {:ok, %{after_seq: nil}}

      raw ->
        case Lax.int(raw) do
          {:ok, n} -> {:ok, %{after_seq: n}}
          _ -> :error
        end
    end
  end

  def query(%{path: "/sockets/bash-events"}, query_string) do
    query = API.query(query_string)

    with {:ok, mode} <- one_of(last(query, "resend_mode"), ["all"]),
         {:ok, resend_all} <- bool(last(query, "resend_all")) do
      {:ok, %{resend_mode: mode, resend_all: resend_all}}
    end
  end

  def query(_route, _query_string), do: {:ok, %{}}

  defp one_of(nil, _values), do: {:ok, nil}
  defp one_of(value, values), do: if(value in values, do: {:ok, value}, else: :error)

  defp datetime(nil), do: {:ok, nil}

  defp datetime(raw) do
    case PyDatetime.parse(raw) do
      {:ok, text} -> {:ok, text}
      _ -> :error
    end
  end

  defp bool(nil), do: {:ok, false}

  defp bool(raw) do
    case Lax.bool(raw) do
      {:ok, value} -> {:ok, value}
      _ -> :error
    end
  end

  defp last(query, name),
    do: Enum.reduce(query, nil, fn {k, v}, found -> if k == name, do: v, else: found end)

  ## Connecting

  @doc """
  Subscribe the calling socket process to conversation `id` (a validated
  path id): `{:ok, frames, sub}` with the text frames to send first, or
  `{:close, code, reason}`.
  """
  def open(route, id, options, principal, subscribe \\ true) do
    # `subscribe`: true subscribes the caller; a pid (the socket that
    # subscribed early, `early/3`) is told `:snapshot_taken` once the
    # snapshot and the log's length are read, marking the snapshot's place
    # among the events it buffers.
    hex = Store.hex(id)
    reader = principal.role == :read

    if reader do
      {dir, _cipher, catalog} = API.catalog()

      cond do
        not Map.has_key?(catalog.records, hex) ->
          {:close, 4004, "Conversation not found"}

        Store.archived?(dir, hex) ->
          {:close, 4010, "Conversation archived"}

        true ->
          case Loaded.get(dir, hex) do
            nil -> {:close, 1013, "conversation_not_running"}
            entry -> start(route, Path.join(dir, hex), entry, options, true, subscribe)
          end
      end
    else
      woken =
        Lifecycle.with_woken(
          hex,
          fn dir, _cipher, entry ->
            {:subscribed, start(route, Path.join(dir, hex), entry, options, false, subscribe)}
          end,
          :unknown
        )

      case woken do
        {:subscribed, result} -> result
        {:json, 410, _} -> {:close, 4010, "Conversation archived"}
        _ -> {:close, 4004, "Conversation not found"}
      end
    end
  end

  @doc """
  The session socket's writer, as `session_socket.py` serves it: the
  client's frames are read from the start, while subscribing waits for the
  state lock a running step holds. `{:ok, sub}`, a stand-in subscription
  for the frames read meanwhile, with the calling process subscribed to
  the conversation's events (buffered by the caller until the snapshot is
  ready); `:sync` when the socket opens as before (a reader, or the events
  socket, which reads only once subscribed).
  """
  def early(%{path: @session}, id, principal) do
    if principal.role == :read do
      :sync
    else
      {dir, _cipher, _catalog} = API.catalog()
      conv_dir = Path.join(dir, Store.hex(id))
      :ok = Subscribers.subscribe(conv_dir)
      {:ok, %{kind: :session, reader: false, mark: nil, conv_dir: conv_dir}}
    end
  end

  def early(_route, _id, _principal), do: :sync

  # Subscribe first, then read the log: an event appended in between is
  # in the mailbox and is deduplicated against the replay.
  defp start(route, conv_dir, entry, options, reader, subscribe) do
    if subscribe == true, do: :ok = Subscribers.subscribe(conv_dir)
    snapshot = entry.state |> Events.full_state() |> shown(reader)
    index = EventLog.index(conv_dir)
    if is_pid(subscribe), do: send(subscribe, :snapshot_taken)

    result =
      case route.path do
        @events -> start_events(index, snapshot, options, reader)
        @session -> start_session(index, snapshot, options, reader)
      end

    with {:ok, frames, sub} <- result, do: {:ok, frames, Map.put(sub, :conv_dir, conv_dir)}
  end

  defp start_events(index, snapshot, options, reader) do
    mode = options.resend_mode || if(options.resend_all, do: "all")

    replay =
      case {mode, options.after_timestamp} do
        {"all", _} ->
          Events.scan(index, nil, %{}, false)

        {"since", ts} when ts != nil ->
          Events.scan(index, nil, %{gte: Events.local_iso(ts)}, false)

        _ ->
          []
      end

    events =
      Enum.map(replay, fn {_i, event} ->
        event |> Model.dump(:redact, exclude_none: true) |> shown(reader)
      end)

    sub = %{
      kind: :events,
      reader: reader,
      replayed: MapSet.new(events, &Object.get(&1, "id"))
    }

    {:ok, Enum.map([snapshot | events], &PyJSON.encode!/1), sub}
  end

  defp start_session(index, snapshot, options, reader) do
    after_seq = options.after_seq
    length = index.length
    through = if length > 0, do: EventLog.seq(index, length - 1)

    sync =
      PyJSON.object(
        [type: "sync"] ++
          if(after_seq != nil, do: [from_seq: after_seq], else: []) ++
          if(through != nil, do: [through_seq: through], else: [])
      )

    replayed = after_seq != nil and through != nil

    durables =
      if replayed do
        for i <- EventLog.index_after_seq(index, after_seq)..(length - 1)//1 do
          {_, event} = EventLog.event(index, i)
          json = event |> Model.dump(:redact, exclude_none: true) |> shown(reader)
          durable(EventLog.seq(index, i), json)
        end
      else
        []
      end

    sub = %{
      kind: :session,
      reader: reader,
      mark: if(replayed, do: through),
      through: through,
      snapshot_time: Object.get(snapshot, "timestamp")
    }

    frames = [sync | durables] ++ [PyJSON.object(type: "transient", event: snapshot)]
    {:ok, Enum.map(frames, &PyJSON.encode!/1), sub}
  end

  defp durable(seq, event), do: PyJSON.object(type: "durable", seq: seq, event: event)

  @doc """
  `_SessionSubscriber.go_live`: the opening frames (the snapshot last)
  with the events buffered while the snapshot waited, in arrival order,
  around it (`_order_around_snapshot`). `buffered` is `{before, after}`:
  the events that arrived before the snapshot was taken, and those after.
  Of the first, one newer than the snapshot goes after it and the rest
  before: a logged event is newer when it lies past the log's end as read,
  one not logged (a `full_state` published meanwhile) when its timestamp
  is later than the snapshot's. The later arrivals follow, in order. Each
  is sent as `live/3` sends it (one already replayed is not sent again).
  """
  def go_live(frames, sub, {buffered, arrived_after}) do
    {opening, snapshot} = Enum.split(frames, -1)

    {newer, older} =
      Enum.split_with(buffered, fn
        {nil, event} -> later?(Object.get(event, "timestamp"), sub.snapshot_time)
        {seq, _event} -> sub.through == nil or seq > sub.through
      end)

    emit = &Enum.flat_map(&1, fn {seq, event} -> live(sub, seq, event) end)
    opening ++ emit.(older) ++ snapshot ++ emit.(newer) ++ emit.(arrived_after)
  end

  ## Live

  # event.timestamp > snapshot.timestamp, as datetimes (naive ISO text).
  defp later?(a, b) when is_binary(a) and is_binary(b) do
    case {NaiveDateTime.from_iso8601(a), NaiveDateTime.from_iso8601(b)} do
      {{:ok, a}, {:ok, b}} -> NaiveDateTime.compare(a, b) == :gt
      _ -> a > b
    end
  end

  defp later?(_a, _b), do: false

  @doc "The frames for an event the conversation published (`seq` nil if not logged)."
  def live(%{kind: :events} = sub, _seq, event) do
    if MapSet.member?(sub.replayed, Object.get(event, "id")),
      do: [],
      else: [PyJSON.encode!(shown(event, sub.reader))]
  end

  def live(%{kind: :session} = sub, seq, event) do
    event = shown(event, sub.reader)

    cond do
      seq == nil -> [PyJSON.encode!(PyJSON.object(type: "transient", event: event))]
      sub.mark != nil and seq <= sub.mark -> []
      true -> [PyJSON.encode!(durable(seq, event))]
    end
  end

  defp shown(event, true), do: Events.hide_llm_headers(event)
  defp shown(event, false), do: event

  ## Inbound

  @doc """
  The answer to an inbound frame after authentication: `[]` for a
  redundant auth frame, else one error frame.
  """
  def inbound(sub, frame, principal, request) do
    case frame do
      {:text, text} ->
        case PyJSON.decode(text) do
          {:ok, data} ->
            inbound_json(sub, data, principal, request)

          {:error, _} ->
            [error(sub, "JSONDecodeError", "Expecting value: line 1 column 1 (char 0)")]
        end

      _binary ->
        [error(sub, "KeyError", "'text'")]
    end
  end

  defp inbound_json(sub, data, principal, request) do
    if auth_control?(data) do
      []
    else
      case Access.authorize(Config.current(), principal, request) do
        {:error, :forbidden} ->
          [error(sub, "Forbidden", "This needs write access")]

        {:error, :unavailable} ->
          [error(sub, "Unavailable", "The write could not be logged, so it was refused")]

        :ok ->
          deliver(sub, data, Auth.author(principal))
      end
    end
  end

  # Message.model_validate(data), then send_message(message, run=True).
  defp deliver(sub, data, author) do
    with {:ok, message} <- validate_message(data),
         {:ok, message} <- ported(Run.message(message)),
         :ok <- park_or_send(sub.conv_dir, message, author) do
      []
    else
      # After the events the delivery published (they are in this socket's
      # mailbox already), as Python sends the error once send_message raised.
      {:error, code, detail} ->
        send(self(), {:late_frames, [error(sub, code, detail)]})
        []
    end
  end

  defp validate_message(%Object{} = data) do
    case Model.validate("Message", data) do
      {:ok, model} ->
        {:ok, Model.dump(model, :plaintext, exclude_none: true)}

      {:error, {:validation, errors}} ->
        {:error, "ValidationError", PyErrors.validation_error("Message", errors)}

      {:error, {:exception, type, message}} ->
        {:error, type, message}
    end
  end

  defp validate_message(data) do
    error = %{
      type: "model_type",
      loc: [],
      msg: "Input should be a valid dictionary or instance of Message",
      input: data
    }

    {:error, "ValidationError", PyErrors.validation_error("Message", [error])}
  end

  defp ported({:ok, message}), do: {:ok, message}

  defp ported({:error, {:json, _, body}}),
    do: {:error, "NotImplementedError", Object.get(body, "detail")}

  # _park_or_lock_state: while a step's tool calls hold the state lock,
  # the message is parked and saved when the step ends, and the run going
  # reads it (the run asked for meets the one going), so the socket reads
  # on instead of waiting for the step.
  defp park_or_send(conv_dir, message, author) do
    # A user's message ends a /goal loop going (EventService.send_message).
    ActorBox.Conversations.Goal.stop(Path.dirname(conv_dir), Path.basename(conv_dir))

    if Run.running?(conv_dir) and Run.park_message(conv_dir, message, nil, author) == :parked,
      do: :ok,
      else: send_and_run(Path.basename(conv_dir), message, author)
  end

  defp send_and_run(hex, message, author) do
    result =
      Lifecycle.with_woken(
        hex,
        fn dir, cipher, entry ->
          case Run.deliver(dir, hex, cipher, entry, message, nil, author) do
            {:ok, _entry} ->
              case Run.request(dir, hex) do
                :ok ->
                  :ok

                :limit ->
                  {:error, "ConversationRunLimitExceeded",
                   ActorBox.Conversations.RunRoutes.saved_over_limit(hex)}
              end

            {:error, response} ->
              ported({:error, response})
          end
        end,
        :gone
      )

    case result do
      :ok -> :ok
      {:error, _, _} = error -> error
      _ -> {:error, "ServiceInactive", "inactive_service"}
    end
  end

  defp auth_control?(%Object{} = data),
    do:
      Object.get(data, "type") == "auth" and
        Enum.all?(data.pairs, fn {k, _} -> k in ["type", "session_api_key"] end)

  defp auth_control?(_), do: false

  defp error(%{kind: :session}, code, detail),
    do: PyJSON.encode!(PyJSON.object(type: "error", code: code, detail: detail))

  defp error(%{kind: :events}, code, detail) do
    PyJSON.encode!(
      PyJSON.object(
        id: Wire.uuid4(),
        timestamp: EventLog.timestamp(),
        source: "environment",
        code: code,
        detail: detail,
        kind: "ServerErrorEvent"
      )
    )
  end
end
