defmodule ActorBox.Router do
  @moduledoc """
  HTTP and WebSocket entry point.

  Every request is matched against the Python server's route table
  (`ActorBox.Contract`), so unknown paths answer 404 and wrong methods 405
  exactly as there. `/api` routes then authenticate (`ActorBox.Auth`) and
  check the caller's role (`ActorBox.Access`) before their handler runs. A
  route that is in the contract but not ported yet answers 501 with a plain
  sentence, never a silent 404.
  """
  @behaviour Plug
  import Plug.Conn

  alias ActorBox.{Access, Auth, Config, Contract, Wire}
  alias ActorBox.Sockets.Socket

  @external_resource "priv/contract/openapi.json"
  @openapi File.read!("priv/contract/openapi.json")
  @version @openapi |> JSON.decode!() |> get_in(["info", "version"])

  # Handlers ported so far, by route. Each takes the conn and path params.
  @handlers %{
    {"GET", "/alive"} => :alive,
    {"GET", "/health"} => :alive,
    {"GET", "/ready"} => :ready,
    {"GET", "/server_info"} => :server_info,
    {"GET", "/"} => :server_info,
    {"GET", "/openapi.json"} => :openapi,
    {"HEAD", "/openapi.json"} => :openapi,
    {"GET", "/api/conversations/count"} => :conversation_count
  }

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    path = Contract.decode_path(conn.request_path)
    route_path = route_path(path, Config.root_path(Config.current()))
    conn = ActorBox.CORS.handle(conn, route_path)
    if conn.halted, do: conn, else: route(conn, path, route_path)
  end

  # The path routes match against: the request path without the root path
  # taken from OH_WEB_URL, as Starlette's get_route_path does. A request
  # outside the root path is matched as it is.
  defp route_path(path, ""), do: path
  defp route_path(path, root) when path == root, do: ""

  defp route_path(path, root) do
    size = byte_size(root)

    case path do
      <<^root::binary-size(^size), "/", _::binary>> ->
        binary_part(path, size, byte_size(path) - size)

      _ ->
        path
    end
  end

  defp route(conn, path, route_path) do
    method = if websocket_upgrade?(conn), do: "WS", else: conn.method

    case Contract.match(method, route_path) do
      {:ok, %{method: "WS"} = route, params} ->
        upgrade(conn, route, params)

      {:ok, route, params} ->
        conn |> fetch_query_params() |> dispatch(route, params)

      {:method_not_allowed, allowed} ->
        conn
        |> put_resp_header("allow", Enum.join(allowed, ", "))
        |> json(405, %{detail: "Method Not Allowed"})

      :not_found ->
        redirect_slash(conn, method, path, route_path) || json(conn, 404, %{detail: "Not Found"})
    end
  end

  # Starlette's redirect_slashes: a path that matches only with the trailing
  # slash added or removed is redirected (307) there.
  # The location is built from the decoded path and quoted again the way
  # RedirectResponse quotes it, so "%" passes through unchanged.
  @location_safe ~c":/%#?=@[]!$&'()*+,;"

  defp redirect_slash(_conn, "WS", _path, _route_path), do: nil
  defp redirect_slash(_conn, _method, _path, "/"), do: nil

  defp redirect_slash(conn, method, path, route_path) do
    if Contract.match(method, toggle_slash(route_path)) != :not_found do
      query = if conn.query_string == "", do: "", else: "?" <> conn.query_string
      url = "#{conn.scheme}://#{authority(conn)}#{toggle_slash(path)}#{query}"
      location = URI.encode(url, &(URI.char_unreserved?(&1) or &1 in @location_safe))

      conn
      |> put_resp_header("location", location)
      |> send_resp(307, "")
    end
  end

  # Starlette's URL(scope=...): a well-formed Host header is used as sent,
  # port included; otherwise the host and port the request arrived on.
  @host_header ~r/\A(?:[a-z0-9.-]+|\[[a-f0-9]*:[a-f0-9.:]+\])(?::[0-9]+)?\z/i

  defp authority(conn) do
    case get_req_header(conn, "host") do
      [host] -> if Regex.match?(@host_header, host), do: host, else: server_authority(conn)
      _ -> server_authority(conn)
    end
  end

  defp server_authority(%{scheme: :http, port: 80} = conn), do: conn.host
  defp server_authority(%{scheme: :https, port: 443} = conn), do: conn.host
  defp server_authority(conn), do: "#{conn.host}:#{conn.port}"

  defp toggle_slash(path) do
    if String.ends_with?(path, "/"), do: String.trim_trailing(path, "/"), else: path <> "/"
  end

  defp dispatch(conn, %{path: "/api/" <> _} = route, params) do
    config = Config.current()
    key = conn |> get_req_header("x-session-api-key") |> List.first()

    request = %{
      route: route,
      params: params,
      expose_secrets:
        conn |> get_req_header("x-expose-secrets") |> Enum.any?(&(String.trim(&1) != ""))
    }

    with {:ok, principal} <-
           Auth.authenticate(config, [key], Auth.bearer_token(conn), allow_read: true),
         :ok <- Access.authorize(config, principal, request) do
      handle(conn, route, params)
    else
      :error ->
        json(conn, 401, %{detail: "Unauthorized"})

      {:error, :forbidden} ->
        json(conn, 403, %{detail: "This needs write access"})

      {:error, :unavailable} ->
        json(conn, 503, %{detail: "The write could not be logged, so it was refused"})
    end
  end

  defp dispatch(conn, route, params), do: handle(conn, route, params)

  defp handle(conn, route, params) do
    case Map.fetch(@handlers, {route.method, route.path}) do
      {:ok, handler} ->
        apply_handler(handler, conn, params)

      :error ->
        json(conn, 501, %{
          detail: "Not implemented in actor-box yet: #{route.method} #{route.path}"
        })
    end
  end

  defp apply_handler(:alive, conn, _params), do: json(conn, 200, %{status: "ok"})
  defp apply_handler(:ready, conn, _params), do: json(conn, 200, %{status: "ready"})
  defp apply_handler(:server_info, conn, _params), do: json(conn, 200, server_info())
  defp apply_handler(:conversation_count, conn, _params), do: json(conn, 200, 0)

  defp apply_handler(:openapi, conn, _params) do
    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(200, openapi(Config.root_path(Config.current())))
  end

  # FastAPI lists the root path as the server when one is configured.
  defp openapi(""), do: @openapi

  defp openapi(root) do
    @openapi |> JSON.decode!() |> Map.put("servers", [%{"url" => root}]) |> JSON.encode!()
  end

  defp server_info do
    uptime =
      (System.monotonic_time(:millisecond) - :persistent_term.get({ActorBox, :started_at})) / 1000

    %{
      uptime: uptime,
      idle_time: uptime,
      title: "OpenHands Agent Server",
      version: @version,
      sdk_version: @version,
      tools_version: @version,
      workspace_version: @version,
      build_git_sha: System.get_env("ACTOR_BOX_GIT_SHA"),
      build_git_ref: System.get_env("ACTOR_BOX_GIT_REF"),
      implementation: "actor-box",
      elixir_version: System.version(),
      otp_release: System.otp_release(),
      # Only what is really implemented is advertised: clients use these to
      # decide which routes to call.
      capabilities: [],
      usable_tools: []
    }
  end

  # WebSockets. A credential on the upgrade request is checked here, before
  # the upgrade, so a bad one refuses the handshake (403) as in Python.
  defp upgrade(conn, route, params) do
    conn = fetch_query_params(conn)
    config = Config.current()

    legacy_key =
      conn.query_params["session_api_key"] ||
        conn |> get_req_header("x-session-api-key") |> List.first()

    bearer = Auth.bearer_token(conn)

    principal =
      cond do
        not Auth.enabled?(config) -> {:ok, %Auth.Principal{}}
        legacy_key == nil and bearer == nil -> :first_frame
        true -> Auth.authenticate(config, [legacy_key], bearer, allow_read: true)
      end

    cond do
      Map.has_key?(params, "conversation_id") and not Wire.uuid?(params["conversation_id"]) ->
        conn |> send_resp(403, "") |> halt()

      principal == :error ->
        conn |> send_resp(403, "") |> halt()

      true ->
        principal = if principal == :first_frame, do: nil, else: elem(principal, 1)

        conn
        |> WebSockAdapter.upgrade(Socket, Socket.new(route, params, principal),
          timeout: :infinity
        )
        |> halt()
    end
  end

  defp websocket_upgrade?(conn) do
    conn |> get_req_header("upgrade") |> Enum.any?(&(String.downcase(&1) == "websocket"))
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(status, JSON.encode!(body))
  end
end
