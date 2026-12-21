defmodule ActorBox.RouterTest do
  use ExUnit.Case, async: false
  import Plug.Test

  setup do
    System.put_env("SESSION_API_KEY", "qa-test-key")
    on_exit(fn -> System.delete_env("SESSION_API_KEY") end)
  end

  defp call(method, path, headers \\ []) do
    conn =
      Enum.reduce(headers, conn(method, path), fn {k, v}, c ->
        Plug.Conn.put_req_header(c, k, v)
      end)

    conn = ActorBox.Router.call(conn, ActorBox.Router.init([]))
    {conn.status, JSON.decode!(conn.resp_body)}
  end

  test "probes answer without a key, with the Python server's bodies" do
    assert call(:get, "/alive") == {200, %{"status" => "ok"}}
    assert call(:get, "/health") == {200, %{"status" => "ok"}}
    assert call(:get, "/ready") == {200, %{"status" => "ready"}}
  end

  test "server_info reports the contract version it implements" do
    {200, info} = call(:get, "/server_info")
    assert info["version"] =~ ~r/^\d+\.\d+\.\d+$/
    assert info["implementation"] == "actor-box"
  end

  test "the contract document is served verbatim" do
    {200, spec} = call(:get, "/openapi.json")
    assert map_size(spec["paths"]) > 100
  end

  test "/api requires a session key, in either header form" do
    assert call(:get, "/api/conversations/count") == {401, %{"detail" => "Unauthorized"}}
    assert {401, _} = call(:get, "/api/conversations/count", [{"x-session-api-key", "nope"}])

    assert call(:get, "/api/conversations/count", [{"x-session-api-key", "qa-test-key"}]) ==
             {200, 0}

    assert call(:get, "/api/conversations/count", [{"authorization", "Bearer qa-test-key"}]) ==
             {200, 0}
  end

  test "a contract route that is not ported yet says so" do
    assert {501, %{"detail" => detail}} =
             call(:get, "/api/settings", [{"x-session-api-key", "qa-test-key"}])

    assert detail =~ "Not implemented"
  end
end
