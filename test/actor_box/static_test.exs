defmodule ActorBox.StaticTest do
  # Expected answers are Starlette 1.3's (StaticFiles and FileResponse) as the
  # Python server serves them; test/fixtures/static_starlette.json is
  # recorded from Starlette itself (scripts/fixtures/gen_static.py).
  use ExUnit.Case, async: false
  import Plug.Test

  alias ActorBox.{Config, Mime, Static}

  @fixtures "test/fixtures/static_starlette.json" |> File.read!() |> JSON.decode!()
  @mtime ~U[2026-12-01 10:00:00Z]
  @last_modified "Tue, 01 Dec 2026 10:00:00 GMT"

  setup do
    previous = Config.current()
    root = Path.join(System.tmp_dir!(), "actor-box-static-#{System.unique_integer([:positive])}")
    dir = Path.join(root, "static")
    outside = Path.join(root, "outside")
    File.mkdir_p!(Path.join(dir, "sub"))
    File.mkdir_p!(outside)

    File.write!(Path.join(dir, "index.html"), "<!doctype html>QA\n")
    File.write!(Path.join(dir, "qa.json"), ~s({"qa": "static"}\n))
    File.write!(Path.join(dir, "r.txt"), "0123456789abcdefghij")
    File.write!(Path.join(dir, "sub/x.md"), "inner\n")
    File.write!(Path.join(dir, "empty.txt"), "")
    File.write!(Path.join(outside, "secret.txt"), "secret")
    File.ln_s!(Path.join(outside, "secret.txt"), Path.join(dir, "out-link.txt"))
    File.ln_s!("qa.json", Path.join(dir, "in-link.json"))
    File.ln_s!(outside, Path.join(dir, "out-dir"))

    for file <- ~w(index.html qa.json r.txt sub/x.md empty.txt),
        do: File.touch!(Path.join(dir, file), DateTime.to_unix(@mtime))

    Config.put(%{previous | extra: Map.put(previous.extra, "static_files_path", dir)})
    Static.boot(Config.current())

    on_exit(fn ->
      Config.put(previous)
      Static.boot(previous)
      File.rm_rf!(root)
    end)

    %{dir: dir}
  end

  defp call(method, path, headers \\ []) do
    conn =
      Enum.reduce(headers, conn(method, path), fn {k, v}, conn ->
        Plug.Conn.put_req_header(conn, k, v)
      end)

    ActorBox.Router.call(conn, [])
  end

  defp header(conn, name), do: conn |> Plug.Conn.get_resp_header(name) |> List.first()

  defp etag_of(path),
    do: ~s(") <> Base.encode16(:crypto.hash(:md5, File.read!(path)), case: :lower) <> ~s(")

  describe "the mount" do
    test "/ redirects to index.html, or to /static/ without one", %{dir: dir} do
      conn = call(:get, "/")
      assert {conn.status, header(conn, "location")} == {302, "/static/index.html"}
      assert conn.resp_body == ""

      File.rename!(Path.join(dir, "index.html"), Path.join(dir, "index.moved"))
      conn = call(:get, "/")
      assert {conn.status, header(conn, "location")} == {302, "/static/"}
    end

    test "files are served byte for byte, without a key, with Starlette's headers",
         %{dir: dir} do
      conn = call(:get, "/static/qa.json")
      assert conn.status == 200
      assert conn.resp_body == File.read!(Path.join(dir, "qa.json"))

      assert Enum.reject(conn.resp_headers, fn {k, _} -> k == "vary" end) == [
               {"content-type", "application/json"},
               {"accept-ranges", "bytes"},
               {"content-length", "17"},
               {"last-modified", @last_modified},
               {"etag", etag_of(Path.join(dir, "qa.json"))}
             ]

      assert header(call(:get, "/static/index.html"), "content-type") ==
               "text/html; charset=utf-8"

      assert call(:get, "/static/sub/x.md").resp_body == "inner\n"
      assert call(:get, "/static/in-link.json").status == 200
      assert call(:get, "/static/empty.txt").status == 200
    end

    test "HEAD sends the headers alone" do
      conn = call(:head, "/static/r.txt")
      assert {conn.status, conn.resp_body, header(conn, "content-length")} == {200, "", "20"}
    end

    test "directories, escapes and links out of the directory are 404" do
      not_found = ~S({"detail":"Not Found"})

      for path <- [
            "/static/",
            "/static/sub",
            "/static/sub/",
            "/static/%2e%2e/server_info",
            "/static/sub/%2e%2e/%2e%2e/server_info",
            "/static/out-link.txt",
            "/static/out-dir/secret.txt",
            "/static/qa.json%00",
            "/static/" <> String.duplicate("a", 300),
            "/static/missing"
          ] do
        conn = call(:get, path)
        assert {path, conn.status, conn.resp_body} == {path, 404, not_found}
      end

      assert call(:get, "/static/sub/%2e%2e/qa.json").status == 200
    end

    test "/static without the slash redirects, for any method" do
      for method <- [:get, :post] do
        conn = call(method, "/static")
        assert conn.status == 307
        assert header(conn, "location") == "http://www.example.com/static/"
      end
    end

    test "only GET and HEAD; other methods are 405 without an Allow header" do
      for method <- [:post, :put, :delete, :options] do
        conn = call(method, "/static/qa.json")
        assert {conn.status, conn.resp_body} == {405, ~S({"detail":"Method Not Allowed"})}
        assert header(conn, "allow") == nil
      end
    end

    test "the API still needs its key" do
      ActorBox.Config.put(%{Config.current() | session_api_keys: ["k"]})
      assert call(:get, "/api/conversations/count").status == 401
    end

    test "the OpenAPI document's / is root_redirect while mounted" do
      document = call(:get, "/openapi.json").resp_body |> JSON.decode!()
      assert document["paths"]["/"]["get"]["operationId"] == "root_redirect__get"
    end
  end

  describe "validators" do
    test "If-None-Match, weak or in a list, is 304 with the ETag alone", %{dir: dir} do
      etag = etag_of(Path.join(dir, "r.txt"))
      conn = call(:get, "/static/r.txt", [{"if-none-match", ~s("x", W/#{etag})}])
      assert {conn.status, conn.resp_body} == {304, ""}
      assert Enum.reject(conn.resp_headers, fn {k, _} -> k == "vary" end) == [{"etag", etag}]

      assert call(:get, "/static/r.txt", [{"if-none-match", "*"}]).status == 200
    end

    test "a same-length rewrite in the same second gets a new ETag", %{dir: dir} do
      path = Path.join(dir, "r.txt")
      old = header(call(:get, "/static/r.txt"), "etag")

      File.write!(path, "ABCDEFGHIJabcdefghij")
      File.touch!(path, DateTime.to_unix(@mtime))

      conn = call(:get, "/static/r.txt", [{"if-none-match", old}])
      assert {conn.status, conn.resp_body} == {200, "ABCDEFGHIJabcdefghij"}
      refute header(conn, "etag") == old

      stale = [{"range", "bytes=0-1"}, {"if-range", old}]
      assert call(:get, "/static/r.txt", stale).status == 200
    end

    test "If-None-Match wins over If-Modified-Since" do
      headers = [{"if-none-match", ~s("nope")}, {"if-modified-since", @last_modified}]
      assert call(:get, "/static/r.txt", headers).status == 200
    end

    test "If-Modified-Since in the three HTTP date forms" do
      for {since, status} <- [
            {@last_modified, 304},
            {"Wed, 02 Dec 2026 10:00:00 GMT", 304},
            {"Mon, 30 Nov 2026 10:00:00 GMT", 200},
            {"Tuesday, 01-Dec-26 10:00:00 GMT", 304},
            {"Tue Dec  1 10:00:00 2026", 304},
            {"yesterday", 200}
          ] do
        assert {since, call(:get, "/static/r.txt", [{"if-modified-since", since}]).status} ==
                 {since, status}
      end
    end
  end

  describe "ranges" do
    test "one range is a 206 with Content-Range" do
      conn = call(:get, "/static/r.txt", [{"range", "bytes=0-4"}])
      assert {conn.status, conn.resp_body} == {206, "01234"}
      assert header(conn, "content-range") == "bytes 0-4/20"
      assert header(conn, "content-length") == "5"
    end

    test "several ranges are multipart/byteranges, merged where they overlap" do
      conn = call(:get, "/static/r.txt", [{"range", "bytes=0-1, 5-6"}])
      assert conn.status == 206
      "multipart/byteranges; boundary=" <> boundary = header(conn, "content-type")
      assert byte_size(boundary) == 26

      assert conn.resp_body ==
               "--#{boundary}\r\nContent-Type: text/plain; charset=utf-8\r\n" <>
                 "Content-Range: bytes 0-1/20\r\n\r\n01\r\n" <>
                 "--#{boundary}\r\nContent-Type: text/plain; charset=utf-8\r\n" <>
                 "Content-Range: bytes 5-6/20\r\n\r\n56\r\n--#{boundary}--"

      assert header(conn, "content-length") == Integer.to_string(byte_size(conn.resp_body))
    end

    test "416 and 400 carry Starlette's plain text answers" do
      conn = call(:get, "/static/r.txt", [{"range", "bytes=20-30"}])
      assert {conn.status, conn.resp_body} == {416, ""}
      assert header(conn, "content-range") == "bytes */20"
      assert header(conn, "content-type") == "text/plain; charset=utf-8"
      assert header(conn, "etag") == nil

      conn = call(:get, "/static/r.txt", [{"range", "items=0-1"}])
      assert {conn.status, conn.resp_body} == {400, "Only support bytes range"}
    end

    test "If-Range applies the range only for the current validator" do
      ok = [{"range", "bytes=0-1"}, {"if-range", @last_modified}]
      assert call(:get, "/static/r.txt", ok).status == 206
      stale = [{"range", "bytes=0-1"}, {"if-range", ~s("old")}]
      assert call(:get, "/static/r.txt", stale).status == 200
    end

    test "every Range header parses as Starlette parses it" do
      size = @fixtures["size"]

      for %{"header" => header} = case <- @fixtures["ranges"] do
        expected =
          cond do
            case["ok"] -> {:ok, Enum.map(case["ok"], &List.to_tuple/1)}
            case["malformed"] -> {:malformed, case["malformed"]}
            case["unsatisfiable"] -> :unsatisfiable
          end

        assert {header, Static.parse_range(header, size)} == {header, expected}
      end
    end
  end

  test "file types follow Python's mimetypes tables" do
    tables = Mime.load([])
    :persistent_term.put(Mime, tables)

    try do
      for %{"path" => path, "type" => type} <- @fixtures["mime"] do
        assert {path, Mime.guess(path)} == {path, type}
      end
    after
      :persistent_term.erase(Mime)
    end
  end

  test "a missing static_files_path mounts nothing and / stays the server info" do
    config = Config.current()
    Static.boot(%{config | extra: Map.put(config.extra, "static_files_path", "/nonexistent")})
    assert Static.directory() == nil
    conn = call(:get, "/")
    assert conn.status == 200
    assert JSON.decode!(conn.resp_body)["title"] == "OpenHands Agent Server"
    assert call(:get, "/static/qa.json").status == 404
  end
end
