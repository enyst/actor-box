defmodule ActorBox.InitTest do
  # Expected bodies are the Python server's, captured from a deferred run of
  # openhands-agent-server at the contract's revision.
  use ExUnit.Case, async: false
  import Plug.Test

  @moduletag :capture_log

  alias ActorBox.{Config, Init}
  alias ActorBox.Test.WsClient

  @secret "qa-dormant-secret"
  @gate ~S({"detail":"Internal Server Error","exception":"503: server is in deferred-init state 'dormant'; call POST /api/init first"})

  setup do
    previous = Config.current()
    previous_status = Init.status()

    tmp =
      Path.join(
        System.tmp_dir!(),
        "actor-box-init-#{Base.encode16(:crypto.strong_rand_bytes(6))}"
      )

    File.mkdir_p!(tmp)

    on_exit(fn ->
      Config.put(previous)
      :persistent_term.put({Init, :status}, previous_status)
      System.delete_env("QA_INIT_ENV")
      File.rm_rf!(tmp)
    end)

    %{tmp: tmp}
  end

  defp boot(env) do
    config = Config.load(env, "/nonexistent/actor-box-config.json")
    Config.put(config)
    Init.boot(config)
  end

  defp call(method, path, opts \\ []) do
    conn =
      conn(method, path, opts[:body])
      |> then(fn c ->
        Enum.reduce(opts[:headers] || [], c, fn {k, v}, c -> Plug.Conn.put_req_header(c, k, v) end)
      end)

    conn =
      if opts[:body] != nil and opts[:content_type] != false,
        do: Plug.Conn.put_req_header(conn, "content-type", "application/json"),
        else: conn

    conn = ActorBox.Router.call(conn, [])
    {conn.status, conn.resp_body}
  end

  defp init(body, key \\ @secret),
    do: call(:post, "/api/init", body: body, headers: [{"x-init-api-key", key}])

  describe "a dormant server" do
    setup do: boot(%{"OH_DEFERRED_INIT" => "1", "OH_SECRET_KEY" => @secret})

    test "answers the status routes and reports dormant" do
      assert {200, ~S({"status":"ok"})} = call(:get, "/alive")
      assert {200, ~S({"status":"ready"})} = call(:get, "/ready")
      assert {200, _} = call(:get, "/server_info")
      assert {200, ~S({"state":"dormant","error":null})} = call(:get, "/api/init")
    end

    test "gates /api, /v1 and the app backends with 503, after routing" do
      for {method, path} <- [
            {:get, "/api/settings"},
            {:get, "/api/conversations/00000000-0000-0000-0000-0000000000f3/workspace"},
            {:get, "/v1/models"},
            {:get, "/app-backends/qa-app/index.html"}
          ] do
        assert call(method, path) == {503, @gate}, "#{method} #{path}"
      end

      assert call(:post, "/api/bash/execute_bash_command", body: ~S({"command":"true"})) ==
               {503, @gate}

      assert {404, _} = call(:get, "/api/nope")
    end

    test "reads the JSON body before the gate, as FastAPI does" do
      assert call(:post, "/api/bash/execute_bash_command", body: "not json") ==
               {422,
                ~S({"detail":[{"type":"json_invalid","loc":["body",0],"msg":"JSON decode error","input":{},"ctx":{"error":"Expecting value"}}]})}
    end

    test "refuses every socket at the handshake" do
      pid =
        start_supervised!(
          {Bandit, plug: ActorBox.Router, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)

      for path <- ["/sockets/bash-events", "/sockets/events/0b3c4d5e6f708192a3b4c5d6e7f80910"] do
        assert {403, _} = WsClient.connect(port, path, [])
      end
    end

    test "checks the init key before the body" do
      assert {401, ~S({"detail":"Unauthorized"})} = call(:post, "/api/init", body: "{}")
      assert {401, _} = init(~S({"bogus":1}), "qa-wrong-key")

      assert init(~S({"bogus":1})) ==
               {422,
                ~S({"detail":[{"type":"extra_forbidden","loc":["body","bogus"],"msg":"Extra inputs are not permitted","input":1}]})}

      assert init(~S({"session_api_keys":[""]})) ==
               {422, ~S({"detail":"session_api_keys cannot contain empty keys"})}

      assert {200, ~S({"state":"dormant","error":null})} = call(:get, "/api/init")
    end

    test "a failed init answers 500, takes its env back and stays dormant", %{tmp: tmp} do
      File.write!(Path.join(tmp, "file"), "")
      blocked = Path.join([tmp, "file", "conversations"])

      assert {500, body} =
               init(JSON.encode!(%{conversations_path: blocked, env: %{QA_INIT_ENV: "failed"}}))

      assert body ==
               ~s({"detail":"Internal Server Error","exception":"500: NotADirectoryError: [Errno 20] Not a directory: '#{blocked}'"})

      assert System.get_env("QA_INIT_ENV") == nil
      assert {200, status} = call(:get, "/api/init")
      assert status =~ ~s("state":"dormant","error":"NotADirectoryError)
      assert call(:get, "/api/settings") == {503, @gate}
    end

    test "a successful init delivers keys, secret, root path and env", %{tmp: tmp} do
      body =
        JSON.encode!(%{
          session_api_keys: ["qa-user-key"],
          secret_key: "qa-delivered-secret",
          conversations_path: Path.join(tmp, "conv"),
          web_url: "http://qa.invalid/rt/qa",
          env: %{QA_INIT_ENV: "hello"}
        })

      assert init(body) == {200, ~S({"state":"ready","error":null})}
      assert {200, ~S({"state":"ready","error":null})} = call(:get, "/api/init")
      assert File.dir?(Path.join(tmp, "conv"))
      assert System.get_env("QA_INIT_ENV") == "hello"

      assert {401, _} = call(:get, "/api/conversations/count")

      assert {200, "0"} =
               call(:get, "/api/conversations/count",
                 headers: [{"x-session-api-key", "qa-user-key"}]
               )

      assert {200, ~S({"status":"ok"})} = call(:get, "/rt/qa/alive")

      # The delivered secret is now the init key.
      assert {401, _} = init("{}")

      assert init("{}", "qa-delivered-secret") ==
               {400, ~S({"detail":"server already in state: ready"})}
    end
  end

  test "a gated route is 503 before authentication when boot keys exist" do
    boot(%{"OH_DEFERRED_INIT" => "1", "OH_SESSION_API_KEYS_0" => "qa-boot-key"})

    for headers <- [[], [{"x-session-api-key", "wrong"}], [{"x-session-api-key", "qa-boot-key"}]] do
      assert call(:get, "/api/settings", headers: headers) == {503, @gate}
    end
  end

  test "with no key configured, init is open; then the first delivered key is the init key",
       %{tmp: tmp} do
    boot(%{"OH_DEFERRED_INIT" => "1"})

    body =
      JSON.encode!(%{session_api_keys: ["qa-open-key"], conversations_path: Path.join(tmp, "c")})

    assert call(:post, "/api/init", body: body) == {200, ~S({"state":"ready","error":null})}

    assert {401, _} = call(:post, "/api/init", body: "{}")
    assert init("{}", "qa-open-key") == {400, ~S({"detail":"server already in state: ready"})}
  end

  test "init creates the conversations directory the environment chose over the file",
       %{tmp: tmp} do
    file_dir = Path.join(tmp, "from-file")
    env_dir = Path.join(tmp, "from-env")
    config_path = Path.join(tmp, "config.json")
    File.write!(config_path, JSON.encode!(%{conversations_path: file_dir}))

    config =
      Config.load(
        %{"OH_DEFERRED_INIT" => "1", "OH_CONVERSATIONS_PATH" => env_dir},
        config_path
      )

    Config.put(config)
    Init.boot(config)

    assert call(:post, "/api/init", body: "{}") == {200, ~S({"state":"ready","error":null})}
    assert File.dir?(env_dir)
    refute File.exists?(file_dir)
  end

  test "an empty OH_CONVERSATIONS_PATH is the current directory, and init succeeds" do
    config =
      Config.load(%{"OH_DEFERRED_INIT" => "1", "OH_CONVERSATIONS_PATH" => ""}, "/nonexistent")

    assert config.extra["conversations_path"] == "."
    Config.put(config)
    Init.boot(config)

    assert call(:post, "/api/init", body: "{}") == {200, ~S({"state":"ready","error":null})}
  end

  test "a server not booted deferred answers 404, after the init key" do
    boot(%{"OH_SESSION_API_KEYS_0" => "qa-key"})

    not_available =
      ~S({"detail":"server is not running with deferred_init=True; the /api/init endpoint is not available"})

    assert call(:get, "/api/init") == {404, not_available}
    assert {401, _} = init("{}", "wrong")
    assert init(~S({"bogus":1}), "qa-key") == {404, not_available}

    assert {501, _} =
             call(:get, "/api/agent-profiles", headers: [{"x-session-api-key", "qa-key"}])
  end
end
