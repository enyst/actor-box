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

  Conversations are not ported yet, so the conversation sockets close with
  4004 `Conversation not found` once authenticated, as the Python server
  does for an unknown conversation.
  """
  @behaviour WebSock

  alias ActorBox.{Access, Auth, Config, Wire}

  @auth_timeout_ms 10_000

  @doc """
  State for a new socket. `principal` is set when the upgrade request already
  authenticated (or no credential is required).
  """
  def new(route, params, principal), do: %{route: route, params: params, principal: principal}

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

  def handle_in({text, opcode: :text}, state) do
    case JSON.decode(text) do
      {:ok, %{"type" => "auth"} = frame} ->
        if Map.keys(frame) -- ["type", "session_api_key"] == [],
          do: {:ok, state},
          else: inbound(state)

      _ ->
        inbound(state)
    end
  end

  def handle_in(_frame, state), do: inbound(state)

  @impl true
  def handle_info(:auth_timeout, %{principal: nil} = state),
    do: close(4001, "Authentication failed", state)

  def handle_info(:token_expired, state), do: close(4001, "Token expired", state)
  def handle_info(_message, state), do: {:ok, state}

  defp authenticated(state) do
    if state.principal.expires_at do
      ms = max(round(state.principal.expires_at * 1000) - System.system_time(:millisecond), 0)
      Process.send_after(self(), :token_expired, ms)
    end

    case state.route.path do
      "/sockets/bash-events" -> {:ok, state}
      _conversation_socket -> close(4004, "Conversation not found", state)
    end
  end

  defp inbound(state) do
    request = %{socket: true, route: state.route, params: state.params}

    case Access.authorize(Config.current(), state.principal, request) do
      :ok ->
        bash_error("NotImplementedError", "Bash commands are not ported to actor-box yet", state)

      {:error, :forbidden} ->
        bash_error("Forbidden", "This needs write access", state)

      {:error, :unavailable} ->
        bash_error("Unavailable", "The write could not be logged, so it was refused", state)
    end
  end

  defp bash_error(code, detail, state) do
    frame = %{
      id: Wire.uuid_hex(),
      timestamp: Wire.now_iso(),
      kind: "BashError",
      code: code,
      detail: detail
    }

    {:push, {:text, JSON.encode!(frame)}, state}
  end

  defp close(code, reason, state), do: {:stop, :normal, {code, reason}, state}

  defp string(value) when is_binary(value), do: value
  defp string(_), do: nil
end
