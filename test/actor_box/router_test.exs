defmodule ActorBox.RouterTest do
  use ExUnit.Case, async: false
  import Plug.Test
  alias ActorBox.Test.TokenSigner

  @key "qa-test-key"

  setup do
    previous = ActorBox.Config.current()
    on_exit(fn -> ActorBox.Config.put(previous) end)
    :ok
  end

  defp configure(env, file \\ nil) do
    path =
      Path.join(
        System.tmp_dir!(),
        "actor-box-router-#{Base.encode16(:crypto.strong_rand_bytes(8))}.json"
      )

    if file, do: File.write!(path, JSON.encode!(file))
    ActorBox.Config.put(ActorBox.Config.load(env, path))
  end

  defp call(method, path, headers \\ []) do
    conn =
      Enum.reduce(headers, conn(method, path), fn {k, v}, c ->
        # Plug.Test refuses put_req_header("host"); set it as a server would.
        if k == "host",
          do: %{c | req_headers: [{k, v} | c.req_headers]},
          else: Plug.Conn.put_req_header(c, k, v)
      end)
      |> ActorBox.Router.call([])

    body =
      case JSON.decode(conn.resp_body || "") do
        {:ok, decoded} -> decoded
        {:error, _} -> nil
      end

    {conn.status, body, conn}
  end

  defp status(method, path, headers \\ []), do: method |> call(path, headers) |> elem(0)

  describe "with a session key" do
    setup do: configure(%{"OH_SESSION_API_KEYS_0" => @key})

    test "probes answer without a key, with the Python server's bodies" do
      assert {200, %{"status" => "ok"}, _} = call(:get, "/alive")
      assert {200, %{"status" => "ok"}, _} = call(:get, "/health")
      assert {200, %{"status" => "ready"}, _} = call(:get, "/ready")

      assert {200,
              %{
                "implementation" => "actor-box",
                "capabilities" => [
                  "conversation_configuration_additions_v1",
                  "conversation_model_router_routes_v1",
                  "conversation_mcp_install_v1",
                  "conversation_reactions_v1",
                  "projects_archive_v1"
                ]
              }, _} =
               call(:get, "/server_info")

      assert {200, %{"title" => "OpenHands Agent Server"}, _} = call(:get, "/")
    end

    test "the contract document is served verbatim" do
      {200, spec, conn} = call(:get, "/openapi.json")
      assert map_size(spec["paths"]) > 100
      assert conn.resp_body == File.read!("priv/contract/openapi.json")
      assert Plug.Conn.get_resp_header(conn, "content-type") == ["application/json"]
    end

    test "unknown paths are 404 and wrong methods 405 with Allow, before auth" do
      assert {404, %{"detail" => "Not Found"}, _} = call(:get, "/api/nope")
      assert {404, _, _} = call(:get, "/nope")
      {405, _, conn} = call(:head, "/alive")
      assert Plug.Conn.get_resp_header(conn, "allow") == ["GET"]
      assert {405, %{"detail" => "Method Not Allowed"}, _} = call(:post, "/alive")
      # Allow lists every method of the route, as Starlette does.
      {405, _, conn} = call(:post, "/openapi.json")
      assert Plug.Conn.get_resp_header(conn, "allow") == ["GET, HEAD"]
      # A socket path over plain HTTP is not a route.
      assert status(:get, "/sockets/bash-events") == 404
    end

    test "the key is accepted only in X-Session-API-Key" do
      assert {401, %{"detail" => "Unauthorized"}, _} = call(:get, "/api/conversations/count")
      assert status(:get, "/api/conversations/count", [{"x-session-api-key", "wrong"}]) == 401

      assert status(:get, "/api/conversations/count", [{"authorization", "Bearer #{@key}"}]) ==
               401

      assert status(:get, "/api/conversations/count?session_api_key=#{@key}") == 401
      assert {200, 0, _} = call(:get, "/api/conversations/count", [{"x-session-api-key", @key}])
    end

    test "auth comes before the not-ported answer, which says what is missing" do
      assert status(:get, "/api/tools/catalog") == 401

      assert {501, %{"detail" => detail}, _} =
               call(:get, "/api/tools/catalog", [{"x-session-api-key", @key}])

      assert detail =~ "GET /api/tools/catalog"
    end

    test "routes match the path percent-decoded once, as uvicorn passes it" do
      assert status(:get, "/h%65alth") == 200
      assert status(:head, "/%61pp-backends/demo/a/", [{"x-session-api-key", @key}]) == 501
      {307, _, conn} = call(:get, "/h%65alth/")
      assert Plug.Conn.get_resp_header(conn, "location") == ["http://www.example.com/health"]
    end

    test "a redirect keeps the Host header as sent, port included" do
      for host <- ["example.test:80", "example.test:8000", "[::1]:3000"] do
        {307, _, conn} = call(:get, "/health/", [{"host", host}])
        assert Plug.Conn.get_resp_header(conn, "location") == ["http://#{host}/health"]
      end

      # A malformed Host falls back to the host and port the request came on.
      {307, _, conn} = call(:get, "/health/", [{"host", "bad host"}])
      assert Plug.Conn.get_resp_header(conn, "location") == ["http://www.example.com/health"]
    end

    test "app backends take HEAD and OPTIONS like the other methods" do
      for method <- [:head, :options], path <- ["/app-backends/ext", "/app-backends/ext/a/b"] do
        assert status(method, path, [{"x-session-api-key", @key}]) == 501
      end
    end
  end

  describe "under a root path from OH_WEB_URL" do
    setup do:
            configure(%{
              "OH_SESSION_API_KEYS_0" => @key,
              "OH_WEB_URL" => "https://canvas.test/agent"
            })

    test "routes answer with and without the prefix, as in Python" do
      assert status(:get, "/agent/health") == 200
      assert status(:get, "/health") == 200
      assert status(:get, "/agent/api/conversations/count", [{"x-session-api-key", @key}]) == 200
      assert status(:get, "/agentx/health") == 404
      assert {200, %{"title" => _}, _} = call(:get, "/agent/")
    end

    test "the root itself redirects to its slash, and the document names the server" do
      {307, _, conn} = call(:get, "/agent")
      assert Plug.Conn.get_resp_header(conn, "location") == ["http://www.example.com/agent/"]

      assert {200, %{"servers" => [%{"url" => "/agent"}]}, conn} =
               call(:get, "/agent/openapi.json")

      # Appended after the components, as FastAPI does.
      assert String.ends_with?(conn.resp_body, ~S(,"servers":[{"url":"/agent"}]}))
    end

    test "CORS sees the path without the prefix" do
      {200, _, conn} =
        call(:options, "/agent/api/auth/workspace-session", [
          {"origin", "https://any.test"},
          {"access-control-request-method", "POST"}
        ])

      assert Plug.Conn.get_resp_header(conn, "access-control-allow-origin") == [
               "https://any.test"
             ]
    end
  end

  describe "Starlette's routing details" do
    setup do: configure(%{"OH_SESSION_API_KEYS_0" => @key})

    test "a trailing slash that only matches without it redirects, keeping the query" do
      {307, _, conn} = call(:get, "/health/?x=1")
      assert Plug.Conn.get_resp_header(conn, "location") == ["http://www.example.com/health?x=1"]
      assert status(:get, "/nothing/") == 404
    end

    test "HEAD is allowed where FastAPI registers it, and only there" do
      assert status(:head, "/openapi.json") == 200
      assert status(:head, "/health") == 405
    end

    test "the served document is the live one, status routes included" do
      {200, spec, _} = call(:get, "/openapi.json")
      assert Map.has_key?(spec["paths"], "/health")
      refute Map.has_key?(spec, "servers")
    end
  end

  test "every configured key works and an unlisted one does not" do
    configure(%{"OH_SESSION_API_KEYS_0" => "k0", "OH_SESSION_API_KEYS_1" => "k1"})
    assert status(:get, "/api/conversations/count", [{"x-session-api-key", "k0"}]) == 200
    assert status(:get, "/api/conversations/count", [{"x-session-api-key", "k1"}]) == 200
    assert status(:get, "/api/conversations/count", [{"x-session-api-key", "k2"}]) == 401
  end

  test "with no credential configured, /api is open and ignores headers" do
    configure(%{})
    assert status(:get, "/api/conversations/count") == 200
    assert status(:get, "/api/conversations/count", [{"x-session-api-key", "anything"}]) == 200
  end

  describe "with an issuer key" do
    setup do
      key = TokenSigner.new_key()

      home =
        Path.join(
          System.tmp_dir!(),
          "actor-box-state-#{Base.encode16(:crypto.strong_rand_bytes(8))}"
        )

      System.put_env("OH_PERSISTENCE_DIR", home)
      on_exit(fn -> System.delete_env("OH_PERSISTENCE_DIR") end)

      configure(%{"OH_SECRET_KEY" => "s"}, %{
        "auth_public_keys" => [TokenSigner.config_entry(key)]
      })

      %{key: key, log: Path.join(home, "auth_log.jsonl")}
    end

    test "an api token reads and writes; each write is logged", %{key: key, log: log} do
      bearer = [{"authorization", "Bearer " <> TokenSigner.sign(key, %{"name" => "QA"})}]
      assert status(:get, "/api/conversations/count", bearer) == 200
      refute File.exists?(log)

      assert status(:delete, "/api/conversations/0b3c4d5e6f708192a3b4c5d6e7f80910", bearer) == 404
      [line] = log |> File.read!() |> String.split("\n", trim: true)

      assert %{
               "credential" => "jwt",
               "subject" => "github:1",
               "name" => "QA",
               "method" => "DELETE",
               "route" => "/api/conversations/{conversation_id}",
               "params" => %{"conversation_id" => "0b3c4d5e6f708192a3b4c5d6e7f80910"}
             } = JSON.decode!(line)

      assert line =~ ~r/^\{"time":"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}\+00:00","credential"/
    end

    test "an api:read token reads but every write is refused", %{key: key} do
      bearer = [{"authorization", "Bearer " <> TokenSigner.sign(key, %{"scope" => "api:read"})}]
      assert status(:get, "/api/conversations/count", bearer) == 200

      assert {403, %{"detail" => "This needs write access"}, _} =
               call(:post, "/api/conversations", bearer)

      # X-Expose-Secrets makes any request a write.
      assert status(:get, "/api/conversations/count", [{"x-expose-secrets", "plaintext"} | bearer]) ==
               403
    end

    test "expired, wrong-audience and init tokens get 401", %{key: key} do
      now = System.system_time(:second)

      for claims <- [
            %{"nbf" => now - 900, "exp" => now - 600},
            %{"aud" => "other"},
            %{"scope" => "init"}
          ] do
        bearer = [{"authorization", "Bearer " <> TokenSigner.sign(key, claims)}]
        assert status(:get, "/api/conversations/count", bearer) == 401
      end
    end
  end

  describe "CORS" do
    setup do:
            configure(%{
              "OH_SESSION_API_KEYS_0" => @key,
              "OH_ALLOW_CORS_ORIGINS_0" => "https://canvas.test"
            })

    defp preflight(path, origin) do
      call(:options, path, [
        {"origin", origin},
        {"access-control-request-method", "GET"},
        {"access-control-request-headers", "x-session-api-key"}
      ])
    end

    test "localhost on any port, and configured origins, may preflight" do
      for origin <- ["http://localhost:3000", "http://127.0.0.1:12000", "https://canvas.test"] do
        {200, _, conn} = preflight("/api/conversations/count", origin)
        assert Plug.Conn.get_resp_header(conn, "access-control-allow-origin") == [origin]

        assert Plug.Conn.get_resp_header(conn, "access-control-allow-headers") == [
                 "x-session-api-key"
               ]

        assert Plug.Conn.get_resp_header(conn, "access-control-allow-credentials") == ["true"]
      end
    end

    test "other origins and null get 400 on preflight, and no allow-origin on simple requests" do
      for origin <- ["https://evil.test", "null"] do
        {400, _, conn} = preflight("/api/conversations/count", origin)
        assert conn.resp_body == "Disallowed CORS origin"

        {200, _, conn} =
          call(:get, "/api/conversations/count", [{"origin", origin}, {"x-session-api-key", @key}])

        assert Plug.Conn.get_resp_header(conn, "access-control-allow-origin") == []
        assert Plug.Conn.get_resp_header(conn, "access-control-allow-credentials") == ["true"]
      end
    end

    test "the workspace cookie routes allow any http(s) origin, but not null" do
      {200, _, conn} = preflight("/api/auth/workspace-session", "https://evil.test")

      assert Plug.Conn.get_resp_header(conn, "access-control-allow-origin") == [
               "https://evil.test"
             ]

      assert {200, _, _} =
               preflight("/api/conversations/abc/workspace/index.html", "http://x.test")

      assert {400, _, _} = preflight("/api/auth/workspace-session", "null")
    end
  end

  describe "under a non-ASCII root path" do
    setup do: configure(%{"OH_WEB_URL" => "http://example.test/café"})

    test "the prefix is matched in bytes, on the decoded path" do
      assert status(:get, "/caf%C3%A9/h%65alth") == 200
      {307, _, conn} = call(:get, "/caf%C3%A9/health/?v=1")

      assert Plug.Conn.get_resp_header(conn, "location") ==
               ["http://www.example.com/caf%C3%A9/health?v=1"]

      assert status(:get, "/caféx/health") == 404
    end
  end
end
