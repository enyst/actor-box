defmodule ActorBox.ContractTest do
  use ExUnit.Case, async: true

  alias ActorBox.Contract

  defp captured(method, path) do
    {:ok, _route, params} = Contract.match(method, path)
    params
  end

  test "a {name:path} capture keeps the path as Starlette's .* does" do
    assert captured("HEAD", "/app-backends/demo/a/b/") == %{
             "extension_name" => "demo",
             "path" => "a/b/"
           }

    assert captured("GET", "/app-backends/demo/a/b") == %{
             "extension_name" => "demo",
             "path" => "a/b"
           }

    assert captured("GET", "/app-backends/demo/") == %{"extension_name" => "demo", "path" => ""}

    assert captured("GET", "/app-backends/demo/a//b") == %{
             "extension_name" => "demo",
             "path" => "a//b"
           }

    assert captured("GET", "/app-backends/demo")["extension_name"] == "demo"
  end

  test "a {name} parameter is one non-empty segment, and a trailing slash must match" do
    assert Contract.match("GET", "/app-backends//x") == :not_found
    assert {:ok, %{path: "/alive"}, _} = Contract.match("GET", "/alive")
    assert Contract.match("GET", "/alive/") == :not_found
    assert {:ok, %{path: "/"}, _} = Contract.match("GET", "/")
  end

  test "paths are percent-decoded once, leniently, like urllib's unquote" do
    assert Contract.decode_path("/h%65alth") == "/health"
    assert Contract.decode_path("/a/%2525") == "/a/%25"
    assert Contract.decode_path("/a%zz%2") == "/a%zz%2"
    assert Contract.decode_path("/%ff%e2%82") == "/\uFFFD\uFFFD"
    assert Contract.decode_path("/caf%C3%A9") == "/café"

    path = Contract.decode_path("/%61pp-backends/demo/x%2525/")
    assert captured("GET", path) == %{"extension_name" => "demo", "path" => "x%25/"}
  end
end
