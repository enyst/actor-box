defmodule ActorBox.Sockets.Authenticated do
  @moduledoc """
  A WebSocket that waits for first-frame authentication, as the Python
  server's sockets do: `{"type": "auth", "session_api_key": "..."}`. A bad
  key, or no auth frame within the deadline, closes with code 4001.

  Each socket is its own process; that is the whole point of the port.
  """
  @behaviour WebSock

  @auth_deadline_ms 10_000

  @impl true
  def init(state) do
    if ActorBox.Config.session_api_keys() == [] do
      {:ok, Map.put(state, :authenticated, true)}
    else
      Process.send_after(self(), :auth_deadline, @auth_deadline_ms)
      {:ok, Map.put(state, :authenticated, false)}
    end
  end

  @impl true
  def handle_in({text, opcode: :text}, %{authenticated: false} = state) do
    case JSON.decode(text) do
      {:ok, %{"type" => "auth", "session_api_key" => key}} ->
        if ActorBox.Auth.valid_key?(key),
          do: {:ok, %{state | authenticated: true}},
          else: reject(state)

      _ ->
        reject(state)
    end
  end

  def handle_in(_frame, state), do: {:ok, state}

  @impl true
  def handle_info(:auth_deadline, %{authenticated: false} = state), do: reject(state)
  def handle_info(_msg, state), do: {:ok, state}

  defp reject(state), do: {:stop, :normal, {4001, "Authentication failed"}, state}
end
