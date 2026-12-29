defmodule ActorBox.MCP.RemoteTest do
  use ExUnit.Case, async: false

  alias ActorBox.MCP.{Client, Remote}
  alias ActorBox.PyJSON

  @port 47_821

  # infer_transport_type_from_url, and _normalize_server_for_fastmcp's
  # headers (an explicit transport wins over the URL).
  test "the transport and headers of a remote server" do
    assert {:ok, %{kind: :sse}} = Remote.transport(PyJSON.object(url: "http://h/sse"))
    assert {:ok, %{kind: :sse}} = Remote.transport(PyJSON.object(url: "http://h/sse?x=1"))
    assert {:ok, %{kind: :http}} = Remote.transport(PyJSON.object(url: "http://h/sses"))
    assert {:ok, %{kind: :http}} = Remote.transport(PyJSON.object(url: "http://h/mcp"))

    assert {:ok, %{kind: :http}} =
             Remote.transport(PyJSON.object(url: "http://h/sse", transport: "http"))

    assert {:error, "Invalid URL: ftp://h"} = Remote.transport(PyJSON.object(url: "ftp://h"))

    headers = fn auth ->
      {:ok, %{headers: h}} =
        Remote.transport(
          PyJSON.object(url: "http://h/mcp", headers: PyJSON.object(A: "1"), auth: auth)
        )

      h
    end

    assert headers.(PyJSON.object(strategy: "api_key", value: "k", header_name: "X-Key")) ==
             [{"A", "1"}, {"X-Key", "k"}]

    assert headers.(PyJSON.object(strategy: "api_key", value: "k")) ==
             [{"A", "1"}, {"Authorization", "Bearer k"}]

    assert headers.(PyJSON.object(strategy: "bearer", value: "t")) ==
             [{"A", "1"}, {"Authorization", "Bearer t"}]

    assert headers.(PyJSON.object(strategy: "basic", username: "u", password: "p")) ==
             [{"A", "1"}, {"Authorization", "Basic dTpw"}]

    assert headers.(PyJSON.object(strategy: "header", headers: PyJSON.object(A: "2", B: "3"))) ==
             [{"A", "2"}, {"B", "3"}]

    assert headers.(PyJSON.object(strategy: "none")) == [{"A", "1"}]
    assert headers.("plain") == [{"A", "1"}, {"Authorization", "Bearer plain"}]

    assert {:error, _} =
             Remote.transport(
               PyJSON.object(url: "http://h/mcp", auth: PyJSON.object(strategy: "oauth2"))
             )
  end

  test "events split at blank lines, the rest kept" do
    assert Remote.events("event: endpoint\ndata: /m\n\ndata: a\ndata: b\r\n\r\ndata: c") ==
             {[{"endpoint", "/m"}, {"message", "a\nb"}], "data: c"}
  end

  # The GET stream is tried twice, a second apart, and the session ends
  # with DELETE when the client closes.
  test "Streamable HTTP opens the GET stream twice and deletes the session on close" do
    dir = Path.join(System.tmp_dir!(), "actor-box-mcp-http-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    log = Path.join(dir, "http.log")

    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        {:line, 1024},
        args: [Path.expand("test/support/mcp/stdio_server.exs"), "--http", to_string(@port)],
        env: [{~c"MCP_LOG", String.to_charlist(log)}, {~c"MCP_TOKEN", false}]
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)

    on_exit(fn ->
      System.cmd("kill", ["-KILL", Integer.to_string(os_pid)])
      File.rm_rf!(dir)
    end)

    receive do
      {^port, {:data, {:eol, "listening"}}} -> :ok
    after
      30_000 -> flunk("the MCP test server did not start")
    end

    {:ok, pid} = Client.start(PyJSON.object(url: "http://127.0.0.1:#{@port}/mcp"))
    assert {:ok, [_ | _]} = Client.connect(pid, 30.0)
    Process.sleep(1500)
    Client.close(pid)

    requests =
      for line <- String.split(File.read!(log), "\n", trim: true) do
        {:ok, entry} = PyJSON.decode(line)
        {PyJSON.Object.get(entry, "method"), PyJSON.Object.get(entry, "headers")}
      end

    gets = for {"GET", headers} <- requests, do: headers
    assert length(gets) == 2
    assert Enum.all?(gets, &(PyJSON.Object.get(&1, "mcp-session-id") == "test-session-1"))
    assert {"DELETE", deleted} = List.last(requests)
    assert PyJSON.Object.get(deleted, "mcp-session-id") == "test-session-1"
  end
end
