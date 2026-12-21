defmodule ActorBox.Config do
  @moduledoc """
  Server configuration read from the same environment variables the Python
  agent server reads, so launchers and the verify harness need no changes.
  """

  @doc "Port to listen on (`PORT`, default 8000, the Python server's default)."
  def port, do: "PORT" |> System.get_env("8000") |> String.to_integer()

  @doc """
  Loopback unless a session key is configured, as in the Python server, which
  refuses a non-loopback bind without a credential.
  """
  def bind_ip do
    case System.get_env("HOST") do
      nil -> if session_api_keys() == [], do: {127, 0, 0, 1}, else: {0, 0, 0, 0}
      host -> parse_ip!(host)
    end
  end

  @doc """
  Accepted session keys: `SESSION_API_KEY` plus the list form
  `OH_SESSION_API_KEYS_0`, `OH_SESSION_API_KEYS_1`, ... (used for rotation).
  """
  def session_api_keys do
    listed =
      Stream.iterate(0, &(&1 + 1))
      |> Stream.map(&System.get_env("OH_SESSION_API_KEYS_#{&1}"))
      |> Enum.take_while(&(&1 != nil))

    Enum.reject([System.get_env("SESSION_API_KEY") | listed], &(&1 in [nil, ""]))
  end

  defp parse_ip!(host) do
    {:ok, ip} = host |> String.to_charlist() |> :inet.parse_address()
    ip
  end
end
