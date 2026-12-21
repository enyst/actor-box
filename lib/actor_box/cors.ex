defmodule ActorBox.CORS do
  @moduledoc """
  CORS with the Python server's behaviour (Starlette's `CORSMiddleware`, as
  configured in `middleware.py`):

    * default routes allow `localhost`, `127.0.0.1` and `DOCKER_HOST_ADDR`
      on any port and scheme, plus `allow_cors_origins` and
      `allow_cors_origin_regex`, always with credentials;
    * the workspace cookie routes (`/api/auth/workspace-session` and
      `/api/conversations/{id}/workspace/...`) allow any `http(s)` origin,
      never `Origin: null`;
    * a preflight from a disallowed origin answers 400
      `Disallowed CORS origin`; a simple request still goes through, without
      `Access-Control-Allow-Origin`.
  """
  @behaviour Plug
  import Plug.Conn

  @allow_methods "DELETE, GET, HEAD, OPTIONS, PATCH, POST, PUT"
  @workspace_origin ~r/\Ahttps?:\/\/.+\z/
  @workspace_static ~r/\A\/api\/conversations\/[^\/]+\/workspace(\/|\z)/

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts), do: handle(conn, conn.request_path)

  @doc "Apply CORS; `route_path` is the request path without the root path."
  def handle(conn, route_path) do
    case get_req_header(conn, "origin") do
      [] -> conn
      [origin | _] -> handle(conn, origin, allowed?(route_path, origin))
    end
  end

  defp handle(%{method: "OPTIONS"} = conn, origin, allowed?) do
    case get_req_header(conn, "access-control-request-method") do
      [] -> simple(conn, origin, allowed?)
      [_ | _] -> preflight(conn, origin, allowed?)
    end
  end

  defp handle(conn, origin, allowed?), do: simple(conn, origin, allowed?)

  defp preflight(conn, origin, allowed?) do
    conn =
      conn
      |> put_resp_header("vary", "Origin")
      |> put_resp_header("access-control-allow-methods", @allow_methods)
      |> put_resp_header("access-control-max-age", "600")
      |> put_resp_header("access-control-allow-credentials", "true")
      |> then(
        &if allowed?, do: put_resp_header(&1, "access-control-allow-origin", origin), else: &1
      )

    conn =
      case get_req_header(conn, "access-control-request-headers") do
        [requested | _] -> put_resp_header(conn, "access-control-allow-headers", requested)
        [] -> conn
      end

    {status, body} = if allowed?, do: {200, "OK"}, else: {400, "Disallowed CORS origin"}

    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(status, body)
    |> halt()
  end

  defp simple(conn, origin, allowed?) do
    register_before_send(conn, fn conn ->
      conn = put_resp_header(conn, "access-control-allow-credentials", "true")

      if allowed? do
        conn
        |> put_resp_header("access-control-allow-origin", origin)
        |> put_resp_header("vary", vary_with_origin(get_resp_header(conn, "vary")))
      else
        conn
      end
    end)
  end

  defp vary_with_origin([]), do: "Origin"
  defp vary_with_origin([existing | _]), do: existing <> ", Origin"

  @doc "Whether `origin` may call `path` with credentials."
  def allowed?(path, origin) do
    if workspace_cookie_path?(path),
      do: Regex.match?(@workspace_origin, origin),
      else: default_allowed?(origin)
  end

  defp default_allowed?(origin) do
    config = ActorBox.Config.current()
    host = URI.parse(origin).host
    docker_host = System.get_env("DOCKER_HOST_ADDR")

    host in ["localhost", "127.0.0.1"] or
      (docker_host not in [nil, ""] and host == docker_host) or
      origin in config.allow_cors_origins or
      regex_allows?(config.allow_cors_origin_regex, origin)
  end

  defp regex_allows?(nil, _origin), do: false

  # Python's re.fullmatch.
  defp regex_allows?(source, origin),
    do: Regex.match?(Regex.compile!("\\A(?:" <> source <> ")\\z"), origin)

  defp workspace_cookie_path?(path),
    do: path == "/api/auth/workspace-session" or Regex.match?(@workspace_static, path)
end
