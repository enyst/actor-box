defmodule ActorBox.Auth do
  @moduledoc """
  Session-key authentication, matching the Python server's contract:
  `X-Session-API-Key: <key>` or `Authorization: Bearer <key>` on HTTP, and
  `{"type": "auth", "session_api_key": "<key>"}` as a socket's first frame.

  With no key configured, every request is allowed (the Python server's
  unauthenticated mode, which only binds loopback).
  """

  @doc "Whether `candidate` is one of the configured keys (constant time)."
  def valid_key?(candidate) when is_binary(candidate) do
    case ActorBox.Config.session_api_keys() do
      [] -> true
      keys -> Enum.reduce(keys, false, &(Plug.Crypto.secure_compare(&1, candidate) or &2))
    end
  end

  def valid_key?(_), do: ActorBox.Config.session_api_keys() == []

  @doc "The credential an HTTP request carries, or nil."
  def request_key(conn) do
    case Plug.Conn.get_req_header(conn, "x-session-api-key") do
      [key | _] ->
        key

      [] ->
        case Plug.Conn.get_req_header(conn, "authorization") do
          ["Bearer " <> token | _] -> String.trim(token)
          _ -> nil
        end
    end
  end
end
