defmodule ActorBox.WorkspaceSessionTest do
  # Expected Set-Cookie values are the Python server's, captured live from
  # its auth_router (Starlette's set_cookie and http.cookies) at the
  # contract's revision.
  use ExUnit.Case, async: false
  import Plug.Test

  alias ActorBox.Auth.Principal
  alias ActorBox.{Config, WorkspaceSessions}
  alias ActorBox.Test.TokenSigner

  @key "qa-ws-key"
  @cookie ~r/\Aoh_workspace_session_key=([A-Za-z0-9_-]{43}); HttpOnly; Max-Age=(\d+); Path=(\S+); (.*)\z/

  setup do
    previous = Config.current()
    on_exit(fn -> Config.put(previous) end)
    configure(%{"OH_SESSION_API_KEYS_0" => @key})
    :ok
  end

  defp configure(env, file \\ %{}) do
    path = Path.join(System.tmp_dir!(), "actor-box-ws-#{System.unique_integer([:positive])}.json")
    File.write!(path, JSON.encode!(file))
    Config.put(Config.load(env, path))
  end

  defp call(method, path, headers \\ []) do
    headers
    |> Enum.reduce(conn(method, path), fn
      {"host", v}, c -> %{c | req_headers: [{"host", v} | c.req_headers]}
      {k, v}, c -> Plug.Conn.put_req_header(c, k, v)
    end)
    |> ActorBox.Router.call([])
  end

  defp set_cookie(conn), do: conn |> Plug.Conn.get_resp_header("set-cookie") |> List.first()

  defp mint(headers) do
    call(:post, "/api/auth/workspace-session", [{"x-session-api-key", @key} | headers])
  end

  describe "POST /api/auth/workspace-session" do
    test "mints a random HttpOnly cookie, Secure and Partitioned on loopback" do
      conn = mint([{"host", "127.0.0.1:8000"}])
      assert {conn.status, conn.resp_body} == {204, ""}

      [_, token, max_age, path, rest] = Regex.run(@cookie, set_cookie(conn))

      assert {max_age, path, rest} ==
               {"3600", "/api/conversations", "SameSite=none; Secure; Partitioned"}

      refute token == @key
      assert %Principal{kind: :session_api_key} = WorkspaceSessions.lookup(token)
    end

    test "needs the header: none, a wrong one, or only the cookie is 401 with no cookie" do
      for headers <- [
            [],
            [{"x-session-api-key", "wrong"}],
            [{"cookie", "oh_workspace_session_key=#{@key}"}]
          ] do
        conn = call(:post, "/api/auth/workspace-session", headers)
        assert {conn.status, conn.resp_body} == {401, ~S({"detail":"Unauthorized"})}
        assert set_cookie(conn) == nil
      end
    end

    test "a body is ignored" do
      conn =
        conn(:post, "/api/auth/workspace-session", ~S({"ignored": true}))
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.Conn.put_req_header("x-session-api-key", @key)
        |> ActorBox.Router.call([])

      assert conn.status == 204
    end

    test "secure context: loopback hosts, HTTPS by X-Forwarded-Proto, X-Forwarded-Host" do
      secure = "SameSite=none; Secure; Partitioned"

      for {headers, expected} <- [
            {[{"host", "LOCALHOST:8000"}], secure},
            {[{"host", "[::1]:8000"}], secure},
            {[{"host", "[::1]"}], secure},
            {[{"host", "10.244.8.163:8000"}], "SameSite=lax"},
            {[{"host", "example.test"}], "SameSite=lax"},
            {[{"host", "10.244.8.163:8000"}, {"x-forwarded-proto", "HTTPS, http"}], secure},
            {[{"host", "10.244.8.163:8000"}, {"x-forwarded-proto", "http"}], "SameSite=lax"},
            {[{"host", "10.244.8.163"}, {"x-forwarded-host", "localhost:3000, evil"}], secure},
            {[{"host", "127.0.0.1"}, {"x-forwarded-host", "example.test"}], "SameSite=lax"},
            {[{"host", "example.test"}, {"x-forwarded-host", "[::1]:3000"}], secure},
            {[{"host", "example.test"}, {"x-forwarded-host", "::1"}], secure},
            {[{"host", "127.0.0.1"}, {"x-forwarded-host", ""}], secure}
          ] do
        [_, _, _, _, rest] = Regex.run(@cookie, set_cookie(mint(headers)))
        assert {headers, rest} == {headers, expected}
      end
    end

    test "behind a path prefix the cookie's path carries it" do
      configure(%{
        "OH_SESSION_API_KEYS_0" => @key,
        "OH_WEB_URL" => "http://example.test/qa-prefix/"
      })

      conn = call(:post, "/qa-prefix/api/auth/workspace-session", [{"x-session-api-key", @key}])
      [_, _, _, path, _] = Regex.run(@cookie, set_cookie(conn))
      assert path == "/qa-prefix/api/conversations"
    end

    test "a token's session ends no later than the token, for read tokens too" do
      key = TokenSigner.new_key()

      configure(%{"OH_SECRET_KEY" => "s"}, %{
        "auth_public_keys" => [TokenSigner.config_entry(key)]
      })

      home =
        Path.join(System.tmp_dir!(), "actor-box-ws-state-#{System.unique_integer([:positive])}")

      System.put_env("OH_PERSISTENCE_DIR", home)
      on_exit(fn -> System.delete_env("OH_PERSISTENCE_DIR") end)

      for scope <- ["api", "api:read"] do
        exp = System.system_time(:second) + 300
        token = TokenSigner.sign(key, %{"scope" => scope, "exp" => exp})
        conn = call(:post, "/api/auth/workspace-session", [{"authorization", "Bearer " <> token}])
        [_, _, max_age, _, _] = Regex.run(@cookie, set_cookie(conn))
        assert String.to_integer(max_age) in 298..300
      end

      # Minting changes nothing on the server, so it is not a logged write.
      refute File.exists?(Path.join(home, "auth_log.jsonl"))
    end
  end

  describe "DELETE /api/auth/workspace-session" do
    test "clears with an empty value and Max-Age=0 on the same path" do
      conn = call(:delete, "/api/auth/workspace-session", [{"x-session-api-key", @key}])
      assert conn.status == 204

      assert set_cookie(conn) ==
               ~s(oh_workspace_session_key=""; HttpOnly; Max-Age=0; Path=/api/conversations; SameSite=lax)

      conn =
        call(:delete, "/api/auth/workspace-session", [
          {"host", "localhost"},
          {"x-session-api-key", @key}
        ])

      assert set_cookie(conn) ==
               ~s(oh_workspace_session_key=""; HttpOnly; Max-Age=0; Path=/api/conversations; SameSite=none; Secure; Partitioned)
    end

    test "still needs the header" do
      assert call(:delete, "/api/auth/workspace-session").status == 401
    end
  end

  describe "the store" do
    setup do
      name = :"ws_store_#{System.unique_integer([:positive])}"
      start_supervised!({WorkspaceSessions, name: name, ttl: 3600, limit: 3})
      %{store: name}
    end

    test "tokens look up their principal; unknown, empty or nil ones do not", %{store: store} do
      principal = %Principal{kind: :session_api_key}
      {token, _} = WorkspaceSessions.create(principal, store)
      assert WorkspaceSessions.lookup(token, store) == principal
      assert WorkspaceSessions.lookup("bogus", store) == nil
      assert WorkspaceSessions.lookup("", store) == nil
      assert WorkspaceSessions.lookup(nil, store) == nil
    end

    test "only digests are held", %{store: store} do
      {token, _} = WorkspaceSessions.create(%Principal{}, store)
      state = :sys.get_state(store)
      refute Map.has_key?(state.sessions, token)
      assert Map.has_key?(state.sessions, :crypto.hash(:sha256, token))
    end

    test "past the limit the oldest session is dropped", %{store: store} do
      tokens = for _ <- 1..4, do: WorkspaceSessions.create(%Principal{}, store) |> elem(0)

      assert Enum.map(tokens, &(WorkspaceSessions.lookup(&1, store) != nil)) == [
               false,
               true,
               true,
               true
             ]
    end

    test "a session ends at the token's exp when that comes first", %{store: store} do
      past = %Principal{kind: :jwt, expires_at: System.system_time(:second) - 1}
      {token, expires_at} = WorkspaceSessions.create(past, store)
      assert WorkspaceSessions.max_age(expires_at) == 0
      assert WorkspaceSessions.lookup(token, store) == nil
    end
  end
end
