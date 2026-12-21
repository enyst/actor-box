defmodule ActorBox.Router do
  @moduledoc """
  HTTP entry point. Routes mirror the Python agent server's public contract
  (`priv/contract/openapi.json`). A route that is in the contract but not yet
  ported answers 501 with a plain explanation rather than a misleading 404.
  """
  use Plug.Router

  @external_resource "priv/contract/openapi.json"
  @contract File.read!("priv/contract/openapi.json")
  @version @contract |> JSON.decode!() |> get_in(["info", "version"])

  plug(:match)
  plug(:dispatch)

  get("/alive", do: json(conn, 200, %{status: "ok"}))
  get("/health", do: json(conn, 200, %{status: "ok"}))
  get("/ready", do: json(conn, 200, %{status: "ready"}))
  get("/server_info", do: json(conn, 200, server_info()))
  get("/", do: json(conn, 200, server_info()))

  get "/openapi.json" do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, @contract)
  end

  get "/sockets/bash-events" do
    conn
    |> WebSockAdapter.upgrade(ActorBox.Sockets.Authenticated, %{path: conn.request_path},
      timeout: 60_000
    )
    |> halt()
  end

  match "/api/*_rest" do
    if ActorBox.Auth.valid_key?(ActorBox.Auth.request_key(conn)) do
      api(conn)
    else
      json(conn, 401, %{detail: "Unauthorized"})
    end
  end

  match(_, do: json(conn, 404, %{detail: "Not Found"}))

  defp api(%{method: "GET", path_info: ["api", "conversations", "count"]} = conn),
    do: json(conn, 200, 0)

  defp api(conn),
    do:
      json(conn, 501, %{
        detail: "Not implemented in actor-box yet: #{conn.method} #{conn.request_path}"
      })

  defp server_info do
    now = System.monotonic_time(:millisecond)
    uptime = (now - :persistent_term.get({ActorBox, :started_at})) / 1000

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
      usable_tools: []
    }
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(body))
  end
end
