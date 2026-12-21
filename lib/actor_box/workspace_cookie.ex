defmodule ActorBox.WorkspaceCookie do
  @moduledoc """
  `POST` and `DELETE /api/auth/workspace-session`, as the Python server's
  `auth_router`: mint or clear the `oh_workspace_session_key` cookie.

  The cookie is scoped to `{root_path}/api/conversations`, HttpOnly, and in a
  secure context (HTTPS by `X-Forwarded-Proto`, or a loopback host)
  `SameSite=none; Secure; Partitioned`, so cross-site iframes may send it.
  Over plain HTTP to another host it is `SameSite=lax`, the only form a
  browser stores there. The `Set-Cookie` text is what Starlette's
  `set_cookie` and Python's `http.cookies` write.
  """
  import Plug.Conn

  alias ActorBox.Auth.Principal
  alias ActorBox.{Config, WorkspaceSessions}

  @name "oh_workspace_session_key"
  @loopback ["localhost", "127.0.0.1", "::1"]

  @doc "Mint a session for `principal` and set its cookie (204)."
  def mint(conn, %Principal{kind: :internal}) do
    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(401, ~S({"detail":"Unauthorized"}))
  end

  def mint(conn, %Principal{} = principal) do
    {token, expires_at} = WorkspaceSessions.create(principal)
    respond(conn, token, WorkspaceSessions.max_age(expires_at))
  end

  @doc "Clear the cookie: an empty value with `Max-Age=0` on the same path (204)."
  def clear(conn), do: respond(conn, "", 0)

  defp respond(conn, value, max_age) do
    conn
    |> put_resp_header("set-cookie", set_cookie(value, max_age, path(), secure_context?(conn)))
    |> send_resp(204, "")
  end

  defp path, do: Config.root_path(Config.current()) <> "/api/conversations"

  @doc """
  The `Set-Cookie` value: Python's `Morsel` writes the attributes in
  alphabetical order, an empty value as `""`, and the server appends
  `Partitioned` to a secure cookie.
  """
  def set_cookie(value, max_age, path, secure?) do
    value = if value == "", do: ~s(""), else: value
    base = "#{@name}=#{value}; HttpOnly; Max-Age=#{max_age}; Path=#{path}"

    if secure?,
      do: base <> "; SameSite=none; Secure; Partitioned",
      else: base <> "; SameSite=lax"
  end

  @doc """
  `_request_is_secure_context`: HTTPS by the first `X-Forwarded-Proto`
  value or the connection, else a loopback host by the first
  `X-Forwarded-Host` value or the request's own host.
  """
  def secure_context?(conn) do
    proto = conn |> header("x-forwarded-proto") |> String.downcase() |> first_value()
    scheme = if proto == "", do: Atom.to_string(conn.scheme), else: proto

    if scheme == "https" do
      true
    else
      forwarded = conn |> header("x-forwarded-host") |> first_value()
      host = if forwarded == "", do: hostname(conn), else: forwarded

      host =
        cond do
          String.starts_with?(host, "[") ->
            host |> String.split("]", parts: 2) |> hd() |> String.trim_leading("[")

          length(String.split(host, ":")) == 2 ->
            host |> String.split(":") |> hd()

          true ->
            host
        end

      String.downcase(host) in @loopback
    end
  end

  defp header(conn, name), do: conn |> get_req_header(name) |> List.first() || ""

  defp first_value(value), do: value |> String.split(",", parts: 2) |> hd() |> String.trim()

  # `request.url.hostname`: the Host header's host part, lowercased and
  # without brackets or port (urllib's rules), else the server's name.
  defp hostname(conn) do
    case get_req_header(conn, "host") do
      [netloc | _] ->
        netloc = netloc |> String.split("@") |> List.last()

        host =
          case String.split(netloc, "[", parts: 2) do
            [_, rest] -> rest |> String.split("]", parts: 2) |> hd()
            [plain] -> plain |> String.split(":", parts: 2) |> hd()
          end

        String.downcase(host)

      [] ->
        conn.host
    end
  end
end
