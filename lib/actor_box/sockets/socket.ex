defmodule ActorBox.Sockets.Socket do
  @moduledoc """
  The server's WebSockets (`/sockets/bash-events`, `/sockets/events/{id}`,
  `/sockets/session/{id}`), one process per connection.

  Authentication follows the Python server (`sockets.py`):

    1. A credential on the upgrade request (the deprecated `session_api_key`
       query parameter or `X-Session-API-Key` header, or
       `Authorization: Bearer <token>`) is checked before the upgrade; a bad
       one refuses the handshake with 403. See `ActorBox.Router`.
    2. Otherwise the first frame must be `{"type": "auth",
       "session_api_key": K}` or `{"type": "auth", "token": T}` within 10
       seconds. Anything else closes with 4001 `Authentication failed`.

  A token's socket closes with 4001 `Token expired` when the token lapses.
  Every inbound frame other than an auth frame is a write (`ActorBox.Access`).

  Once authenticated, the conversation sockets are served by
  `ActorBox.Sockets.ConversationSocket`.
  """
  @behaviour WebSock

  alias ActorBox.{Access, Auth, Bash, Config, PyErrors, PyJSON, Schema}
  alias ActorBox.Bash.Store
  alias ActorBox.Sockets.ConversationSocket

  @auth_timeout_ms 10_000

  @doc """
  State for a new socket. `principal` is set when the upgrade request already
  authenticated (or no credential is required).
  """
  def new(route, params, principal, options \\ %{}),
    do: %{route: route, params: params, principal: principal, options: options, sub: nil}

  @impl true
  def init(%{principal: nil} = state) do
    Process.send_after(self(), :auth_timeout, @auth_timeout_ms)
    {:ok, state}
  end

  def init(state), do: authenticated(state)

  @impl true
  def handle_in({text, opcode: :text}, %{principal: nil} = state) do
    with {:ok, %{"type" => "auth"} = frame} <- JSON.decode(text),
         {:ok, principal} <-
           Auth.authenticate(
             Config.current(),
             [string(frame["session_api_key"])],
             string(frame["token"]),
             allow_read: true
           ) do
      authenticated(%{state | principal: principal})
    else
      _ -> close(4001, "Authentication failed", state)
    end
  end

  def handle_in(_frame, %{principal: nil} = state),
    do: close(4001, "Authentication failed", state)

  def handle_in({text, opcode: :text}, %{sub: %{}} = state),
    do:
      push(
        ConversationSocket.inbound(state.sub, {:text, text}, state.principal, request(state)),
        state
      )

  def handle_in(_frame, %{sub: %{}} = state),
    do:
      push(ConversationSocket.inbound(state.sub, :binary, state.principal, request(state)), state)

  def handle_in({text, opcode: :text}, state) do
    case JSON.decode(text) do
      {:ok, %{"type" => "auth"} = frame} ->
        if Map.keys(frame) -- ["type", "session_api_key"] == [],
          do: {:ok, state},
          else: inbound(state, {:text, text})

      _ ->
        inbound(state, {:text, text})
    end
  end

  # receive_json reads the frame's text: a binary frame has none.
  def handle_in(_frame, state), do: inbound(state, :binary)

  @impl true
  def handle_info(:auth_timeout, %{principal: nil} = state),
    do: close(4001, "Authentication failed", state)

  def handle_info(:token_expired, state), do: close(4001, "Token expired", state)

  def handle_info({:conversation_event, seq, event}, %{opening: %{}} = state),
    do: {:ok, update_in(state.opening.buffered, &[{seq, event} | &1])}

  # The snapshot's place among the buffered events.
  def handle_info(:snapshot_taken, %{opening: %{}} = state),
    do: {:ok, put_in(state.opening.taken, length(state.opening.buffered))}

  def handle_info({:conversation_event, seq, event}, %{sub: %{}} = state),
    do: push(ConversationSocket.live(state.sub, seq, event), state)

  def handle_info({ref, result}, %{opening: %{ref: ref} = opening} = state) do
    Process.demonitor(ref, [:flush])
    state = Map.delete(state, :opening)

    case result do
      {:ok, frames, sub} ->
        buffered = Enum.reverse(opening.buffered)
        split = Enum.split(buffered, opening.taken || length(buffered))
        frames = ConversationSocket.go_live(frames, sub, split)
        push(frames, %{state | sub: sub})

      {:close, code, reason} ->
        close(code, reason, state)
    end
  end

  def handle_info({:conversation_close, code, reason}, %{sub: %{}} = state),
    do: close(code, reason, state)

  def handle_info({:bash_event, event}, %{bash: _} = state),
    do: {:push, {:text, PyJSON.encode!(event)}, state}

  def handle_info({:late_frames, frames}, state), do: push(frames, state)

  def handle_info(_message, state), do: {:ok, state}

  defp authenticated(state) do
    if state.principal.expires_at do
      ms = max(round(state.principal.expires_at * 1000) - System.system_time(:millisecond), 0)
      Process.send_after(self(), :token_expired, ms)
    end

    if ConversationSocket.route?(state.route) do
      id = state.params["conversation_id"]

      case ConversationSocket.early(state.route, id, state.principal) do
        {:ok, sub} ->
          # Frames are read while the snapshot waits for a running step's
          # state lock (`session_socket.py`'s inbound loop); events come
          # buffered until it is ready.
          %{route: route, options: options, principal: principal} = state
          socket = self()

          task =
            Task.async(fn -> ConversationSocket.open(route, id, options, principal, socket) end)

          opening = %{ref: task.ref, buffered: [], taken: nil}
          {:ok, Map.merge(state, %{sub: sub, opening: opening})}

        :sync ->
          case ConversationSocket.open(state.route, id, state.options, state.principal) do
            {:ok, frames, sub} -> push(frames, %{state | sub: sub})
            {:close, code, reason} -> close(code, reason, state)
          end
      end
    else
      bash_open(state)
    end
  end

  # bash_events_socket: subscribed, then every stored event when asked.
  defp bash_open(state) do
    service = Bash.service()

    case Bash.subscribe(service) do
      {:error, :max_subscribers} ->
        close(1013, "Too many bash event connections", state)

      :ok ->
        state = Map.put(state, :bash, service)
        options = state.options || %{}

        if options[:resend_mode] == "all" or
             (options[:resend_mode] == nil and options[:resend_all]) do
          push(Enum.map(stored(service, nil, []), &PyJSON.encode!/1), state)
        else
          {:ok, state}
        end
    end
  end

  defp stored(service, page_id, acc) do
    {items, next} =
      Store.search(service.dir, %{}, false, page_id, 100, service.cipher)

    acc = acc ++ items
    if next, do: stored(service, next, acc), else: acc
  end

  defp request(state), do: %{socket: true, route: state.route, params: state.params}

  defp push([], state), do: {:ok, state}
  defp push(frames, state), do: {:push, Enum.map(frames, &{:text, &1}), state}

  defp inbound(state, frame) do
    with {:ok, data} <- decode(frame),
         :ok <- authorize(state),
         {:ok, request} <- execute_request(data) do
      {:ok, _command, _pid} = Bash.start(state.bash, request)
      {:ok, state}
    else
      {:error, code, detail} -> bash_error(code, detail, state)
    end
  end

  defp decode(:binary), do: {:error, "KeyError", "'text'"}

  defp decode({:text, text}) do
    case PyJSON.decode(text) do
      {:ok, data} ->
        {:ok, data}

      {:error, %PyJSON.DecodeError{msg: msg, pos: pos}} ->
        {:error, "JSONDecodeError", json_error(text, msg, pos)}

      {:error, _} ->
        {:error, "JSONDecodeError", "Expecting value: line 1 column 1 (char 0)"}
    end
  end

  # str(JSONDecodeError): the position as line, column and character.
  defp json_error(text, msg, pos) do
    before = text |> String.codepoints() |> Enum.take(pos)
    newlines = before |> Enum.with_index() |> Enum.filter(&(elem(&1, 0) == "\n"))
    line = length(newlines) + 1
    column = if newlines == [], do: pos + 1, else: pos - elem(List.last(newlines), 1)
    "#{msg}: line #{line} column #{column} (char #{pos})"
  end

  defp authorize(state) do
    case Access.authorize(Config.current(), state.principal, request(state)) do
      :ok ->
        :ok

      {:error, :forbidden} ->
        {:error, "Forbidden", "This needs write access"}

      {:error, :unavailable} ->
        {:error, "Unavailable", "The write could not be logged, so it was refused"}
    end
  end

  # ExecuteBashRequest.model_validate(data).
  defp execute_request(data) when not is_struct(data, PyJSON.Object) do
    error = %{
      type: "model_type",
      loc: [],
      msg: "Input should be a valid dictionary or instance of ExecuteBashRequest",
      input: data
    }

    {:error, "ValidationError", PyErrors.validation_error("ExecuteBashRequest", [error])}
  end

  defp execute_request(data) do
    case Schema.validate("ExecuteBashRequest", data) do
      {:ok, fields} ->
        get = &Map.get(fields, &1)

        {:ok,
         PyJSON.object(
           command: get.("command"),
           cwd: get.("cwd"),
           timeout: get.("timeout") || 300
         )}

      {:error, errors} ->
        {:error, "ValidationError", PyErrors.validation_error("ExecuteBashRequest", errors)}
    end
  end

  defp bash_error(code, detail, state),
    do: {:push, {:text, PyJSON.encode!(Store.error(code, detail))}, state}

  defp close(code, reason, state), do: {:stop, :normal, {code, reason}, state}

  defp string(value) when is_binary(value), do: value
  defp string(_), do: nil
end
