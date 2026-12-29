defmodule ActorBox.MCPTestHTTPTest do
  # test/fixtures/mcp_test_http.json is the Python server's answers to
  # `POST /api/mcp/test` (scripts/fixtures/gen_mcp_test_http.py), probing
  # the test MCP server (test/support/mcp/stdio_server.exs, `{server}` in
  # the bodies) over stdio and, for an `http` scenario, over HTTP on the
  # recorded port. Each scenario runs on a fresh temporary root; every
  # step must answer the same status and JSON body.
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import Plug.Test

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  @fixture_path "test/fixtures/mcp_test_http.json"
  @external_resource @fixture_path

  {:ok, fixture} = PyJSON.decode(File.read!(@fixture_path))
  @session_key Object.get(fixture, "session_key")
  @secret_key Object.get(fixture, "secret_key")
  @port Object.get(fixture, "port")
  @server Path.expand("test/support/mcp/stdio_server.exs")
  @env_names ~w(OH_PERSISTENCE_DIR OPENHANDS_AGENT_SERVER_CONFIG_PATH) ++
               Enum.flat_map(
                 Object.get(fixture, "scenarios"),
                 &Object.keys(Object.get(&1, "env") || %Object{})
               )

  setup do
    previous = ActorBox.Config.current()
    env = Map.new(@env_names, &{&1, System.get_env(&1)})

    on_exit(fn ->
      ActorBox.Config.put(previous)

      for {name, value} <- env,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
    end)

    :ok
  end

  for scenario <- Object.get(fixture, "scenarios") do
    @scenario scenario
    @tag timeout: 300_000
    test "the Python server's answers: #{Object.get(scenario, "name")}" do
      replay(@scenario)
    end
  end

  test "an OAuth server is not probed (501)" do
    root = fresh_root()

    conn =
      post(
        ~s({"server":{"url":"http://127.0.0.1:1/mcp","auth":{"strategy":"oauth2"}}}),
        root
      )

    assert conn.status == 501
    assert conn.resp_body =~ "OAuth for MCP servers"
  end

  defp fresh_root do
    tmp =
      Path.join(System.tmp_dir!(), "qa-mcp-test-#{Base.encode16(:crypto.strong_rand_bytes(6))}")

    File.mkdir_p!(tmp)
    root = ActorBox.Static.realpath(tmp)
    System.put_env("OH_PERSISTENCE_DIR", Path.join(root, ".openhands"))
    System.put_env("OPENHANDS_AGENT_SERVER_CONFIG_PATH", Path.join(root, "config.json"))
    root
  end

  defp configure(root, secret_key) do
    env =
      %{
        "OH_CONVERSATIONS_PATH" => Path.join(root, "conversations"),
        "OH_WORKSPACE_ROOT" => Path.join(root, "workspace")
      }
      |> Map.merge(if secret_key, do: %{"OH_SECRET_KEY" => @secret_key}, else: %{})

    # The session key in the config file: in the environment it would
    # also become the secret key.
    config_path = Path.join(root, "config.json")
    File.write!(config_path, JSON.encode!(%{"session_api_keys" => [@session_key]}))
    ActorBox.Config.put(ActorBox.Config.load(env, config_path))
  end

  defp replay(scenario) do
    root = fresh_root()
    configure(root, Object.get(scenario, "secret_key") == true)
    for {k, v} <- (Object.get(scenario, "env") || %Object{}).pairs, do: System.put_env(k, v)
    http = if spec = Object.get(scenario, "http"), do: start_http(Object.get(spec, "token"))

    try do
      for step <- Object.get(scenario, "steps") do
        case Object.fetch(step, "put_secret") do
          {:ok, secret} ->
            conn =
              conn(:put, "/api/settings/secrets", PyJSON.encode!(secret))
              |> Plug.Conn.put_req_header("content-type", "application/json")
              |> Plug.Conn.put_req_header("x-session-api-key", @session_key)
              |> ActorBox.Router.call([])

            assert conn.status == 200, conn.resp_body

          :error ->
            body = Object.get(step, "raw") || Object.get(step, "body")
            conn = post(String.replace(body, "{server}", @server), root)
            {:ok, data} = PyJSON.decode(String.replace(conn.resp_body, @server, "{server}"))

            assert {body, conn.status, data} ==
                     {body, Object.get(step, "status"), Object.get(step, "response")}
        end
      end
    after
      if http, do: stop_http(http)
      File.rm_rf!(root)
    end
  end

  defp post(body, _root) do
    conn(:post, "/api/mcp/test", body)
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> Plug.Conn.put_req_header("x-session-api-key", @session_key)
    |> ActorBox.Router.call([])
  end

  defp start_http(token) do
    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        args: [@server, "--http", Integer.to_string(@port)],
        env: [{~c"MCP_TOKEN", String.to_charlist(token)}]
      ])

    receive do
      {^port, {:data, "listening" <> _}} -> port
    after
      30_000 -> flunk("the MCP test server did not start")
    end
  end

  defp stop_http(port) do
    {:os_pid, pid} = Port.info(port, :os_pid)
    System.cmd("kill", ["-KILL", Integer.to_string(pid)])
  end
end
