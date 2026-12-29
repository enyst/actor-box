# A small MCP server on stdio (newline-delimited JSON-RPC 2.0), for the
# differential tests: Python's SDK and actor-box both spawn it. It logs
# every message it receives to $MCP_LOG (one JSON line each) when set.
# Tools: echo (text), add (structured), picture (an image), fail (an
# error result), fruit (a parameter named `_count`). With $MCP_EXTRA_TOOLS
# set, also getenv (the value of the environment variable `name`) and
# sleep (answers after `ms` milliseconds).
#
# `--http PORT` serves the same over HTTP instead: Streamable HTTP at
# `/mcp` (initialize answered as JSON with a session id, a tool call as an
# event stream, notifications 202, GET 405, DELETE 200) and the older SSE
# transport at `/sse` (an `endpoint` event, then POSTs to `/messages`
# answered on the stream). Each HTTP request is logged to $MCP_LOG: its
# method, path, the headers that matter and the JSON body. A request
# without `authorization: Bearer secret-token` (when $MCP_TOKEN is set to
# that token) is answered 401.
defmodule MCPTestServer do
  @tools [
    %{
      "name" => "echo",
      "description" => "Echo the text back.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{"text" => %{"type" => "string", "description" => "What to echo."}},
        "required" => ["text"]
      }
    },
    %{
      "name" => "add",
      "description" => "Add two integers.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{"a" => %{"type" => "integer"}, "b" => %{"type" => "integer"}},
        "required" => ["a", "b"]
      },
      "annotations" => %{"readOnlyHint" => true, "title" => "Adder"}
    },
    %{
      "name" => "picture",
      "description" => "A tiny picture.",
      "inputSchema" => %{"type" => "object", "properties" => %{}}
    },
    %{
      "name" => "fail",
      "inputSchema" => %{"type" => "object", "properties" => %{"why" => %{"type" => "string"}}}
    },
    %{
      "name" => "fruit",
      "description" => "Names a fruit.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{"kind" => %{"type" => "string"}, "_count" => %{"type" => "integer"}},
        "required" => ["kind"]
      }
    }
  ]

  @extra_tools [
    %{
      "name" => "getenv",
      "description" => "An environment variable's value.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{"name" => %{"type" => "string"}},
        "required" => ["name"]
      }
    },
    %{
      "name" => "sleep",
      "description" => "Answers after a while.",
      "inputSchema" => %{"type" => "object", "properties" => %{"ms" => %{"type" => "integer"}}}
    }
  ]

  defp tools, do: if(System.get_env("MCP_EXTRA_TOOLS"), do: @tools ++ @extra_tools, else: @tools)

  def main do
    case System.argv() do
      ["--http", port] -> MCPTestServer.HTTP.serve(String.to_integer(port))
      _ -> loop()
    end
  end

  @doc "The answer to one JSON-RPC message: a map to send back, or nil (a notification)."
  def answer(%{"id" => id, "method" => method} = msg),
    do: response(id, result(method, msg["params"] || %{}))

  def answer(_notification), do: nil

  defp loop do
    case IO.read(:stdio, :line) do
      :eof ->
        :ok

      {:error, _} ->
        :ok

      line ->
        line = String.trim(line)

        if line != "" do
          log(line)
          handle(JSON.decode!(line))
        end

        loop()
    end
  end

  defp log(line) do
    case System.get_env("MCP_LOG") do
      nil -> :ok
      path -> File.write!(path, line <> "\n", [:append])
    end
  end

  defp handle(msg) do
    case answer(msg) do
      nil -> :ok
      map -> send_line(map)
    end
  end

  defp result("initialize", params) do
    {:ok,
     %{
       "protocolVersion" => params["protocolVersion"],
       "capabilities" => %{"tools" => %{"listChanged" => false}},
       "serverInfo" => %{"name" => "actor-box-test", "version" => "1.0.0"}
     }}
  end

  defp result("ping", _), do: {:ok, %{}}
  defp result("tools/list", _), do: {:ok, %{"tools" => tools()}}

  defp result("tools/call", %{"name" => "echo", "arguments" => args}),
    do: {:ok, %{"content" => [%{"type" => "text", "text" => args["text"]}], "isError" => false}}

  defp result("tools/call", %{"name" => "add", "arguments" => %{"a" => a, "b" => b}}),
    do:
      {:ok,
       %{
         "content" => [%{"type" => "text", "text" => Integer.to_string(a + b)}],
         "structuredContent" => %{"sum" => a + b},
         "isError" => false
       }}

  defp result("tools/call", %{"name" => "picture"}),
    do:
      {:ok,
       %{
         "content" => [
           %{"type" => "text", "text" => "Here it is."},
           %{"type" => "image", "data" => "iVBORw0KGgo=", "mimeType" => "image/png"}
         ],
         "isError" => false
       }}

  defp result("tools/call", %{"name" => "fail"} = params),
    do:
      {:ok,
       %{
         "content" => [
           %{
             "type" => "text",
             "text" => "It failed: " <> ((params["arguments"] || %{})["why"] || "no reason")
           }
         ],
         "isError" => true
       }}

  defp result("tools/call", %{"name" => "fruit", "arguments" => args}),
    do:
      {:ok,
       %{
         "content" => [
           %{"type" => "text", "text" => "#{args["_count"] || 1} #{args["kind"]}"}
         ],
         "isError" => false
       }}

  defp result("tools/call", %{"name" => "getenv", "arguments" => %{"name" => name}}),
    do:
      {:ok,
       %{
         "content" => [%{"type" => "text", "text" => System.get_env(name, "")}],
         "isError" => false
       }}

  defp result("tools/call", %{"name" => "sleep"} = params) do
    Process.sleep((params["arguments"] || %{})["ms"] || 0)
    {:ok, %{"content" => [%{"type" => "text", "text" => "slept"}], "isError" => false}}
  end

  defp result("tools/call", %{"name" => name}), do: {:error, -32602, "Unknown tool: " <> name}
  defp result(method, _), do: {:error, -32601, "Method not found: " <> method}

  defp response(id, {:ok, result}), do: %{"jsonrpc" => "2.0", "id" => id, "result" => result}

  defp response(id, {:error, code, message}),
    do: %{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => code, "message" => message}}

  defp send_line(map), do: IO.write(JSON.encode!(map) <> "\n")

  def log_json(map) do
    case System.get_env("MCP_LOG") do
      nil -> :ok
      path -> File.write!(path, JSON.encode!(map) <> "\n", [:append])
    end
  end
end

defmodule MCPTestServer.HTTP do
  @session "test-session-1"
  @logged ~w(accept authorization content-type last-event-id mcp-protocol-version mcp-session-id x-test)

  def serve(port) do
    {:ok, listen} =
      :gen_tcp.listen(port, [
        :binary,
        packet: :http_bin,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    # SSE streams by session id.
    :ets.new(:streams, [:named_table, :public])
    IO.puts("listening")
    accept(listen)
  end

  defp accept(listen) do
    {:ok, socket} = :gen_tcp.accept(listen)
    pid = spawn(fn -> receive(do: (:go -> connection(socket))) end)
    :ok = :gen_tcp.controlling_process(socket, pid)
    send(pid, :go)
    accept(listen)
  end

  defp connection(socket) do
    case read_request(socket) do
      {:ok, method, path, headers, body} ->
        # A late notification is late to arrive, too.
        if String.contains?(body, "notifications/"),
          do: Process.sleep(String.to_integer(System.get_env("MCP_NOTIFY_DELAY", "0")))

        log(method, path, headers, body)

        case route(method, path, headers, body, socket) do
          :keep -> connection(socket)
          :stream -> :ok
        end

      _closed ->
        :gen_tcp.close(socket)
    end
  end

  defp read_request(socket) do
    :inet.setopts(socket, packet: :http_bin)

    with {:ok, {:http_request, method, {:abs_path, path}, _}} <- :gen_tcp.recv(socket, 0),
         {:ok, headers} <- read_headers(socket, %{}) do
      length = String.to_integer(Map.get(headers, "content-length", "0"))
      :inet.setopts(socket, packet: :raw)

      body =
        if length > 0 do
          {:ok, body} = :gen_tcp.recv(socket, length)
          body
        else
          ""
        end

      {:ok, to_string(method), path, headers, body}
    end
  end

  defp read_headers(socket, acc) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, {:http_header, _, name, _, value}} ->
        read_headers(socket, Map.put(acc, String.downcase(to_string(name)), value))

      {:ok, :http_eoh} ->
        {:ok, acc}

      other ->
        other
    end
  end

  defp log(method, path, headers, body) do
    MCPTestServer.log_json(%{
      "method" => method,
      "path" => path,
      "headers" => Map.take(headers, @logged),
      "body" => if(body == "", do: nil, else: JSON.decode!(body))
    })
  end

  defp route(method, path, headers, body, socket) do
    token = System.get_env("MCP_TOKEN")

    cond do
      token != nil and headers["authorization"] != "Bearer " <> token ->
        reply(socket, 401, [{"content-type", "application/json"}], ~s({"error":"invalid_token"}))

      path == "/mcp" ->
        streamable(method, headers, body, socket)

      path == "/sse" and method == "GET" ->
        sse_stream(socket)

      String.starts_with?(path, "/messages") and method == "POST" ->
        msg = JSON.decode!(body)
        reply(socket, 202, [{"content-type", "text/plain"}], "Accepted")

        case {MCPTestServer.answer(msg), :ets.lookup(:streams, @session)} do
          {nil, _} -> :ok
          {answer, [{_, stream}]} -> send(stream, {:event, "message", JSON.encode!(answer)})
          _ -> :ok
        end

        :keep

      true ->
        reply(socket, 404, [{"content-type", "text/plain"}], "Not Found")
    end
  end

  # $MCP_NOTIFY_DELAY (ms) holds a notification back (before it is logged); $MCP_STATELESS
  # gives no session id; $MCP_LINGER (ms) keeps a tool call's event stream
  # open that long after its response (chunked), as a server may.
  defp streamable("POST", _headers, body, socket) do
    msg = JSON.decode!(body)
    session = if System.get_env("MCP_STATELESS"), do: [], else: [{"mcp-session-id", @session}]

    case MCPTestServer.answer(msg) do
      nil ->
        reply(socket, 202, [], "")

      answer ->
        linger = String.to_integer(System.get_env("MCP_LINGER", "0"))

        cond do
          msg["method"] == "tools/call" and linger > 0 ->
            :gen_tcp.send(
              socket,
              "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\n" <>
                Enum.map_join(session, fn {k, v} -> "#{k}: #{v}\r\n" end) <> "\r\n"
            )

            chunk(socket, "id: e1\nevent: message\ndata: #{JSON.encode!(answer)}\n\n")
            Process.sleep(linger)
            :gen_tcp.send(socket, "0\r\n\r\n")
            :keep

          msg["method"] == "tools/call" ->
            # An event stream: a priming event, then the response.
            data =
              "id: p1\nevent: message\ndata: \n\n" <>
                "id: e1\nevent: message\ndata: #{JSON.encode!(answer)}\n\n"

            reply(socket, 200, [{"content-type", "text/event-stream"} | session], data)

          true ->
            reply(
              socket,
              200,
              [{"content-type", "application/json"} | session],
              JSON.encode!(answer)
            )
        end
    end
  end

  defp streamable("GET", _headers, _body, socket),
    do: reply(socket, 405, [{"content-type", "text/plain"}], "Method Not Allowed")

  defp streamable("DELETE", _headers, _body, socket), do: reply(socket, 200, [], "")
  defp streamable(_, _headers, _body, socket), do: reply(socket, 405, [], "")

  defp sse_stream(socket) do
    :gen_tcp.send(
      socket,
      "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ncache-control: no-store\r\ntransfer-encoding: chunked\r\n\r\n"
    )

    :ets.insert(:streams, {@session, self()})
    chunk(socket, "event: endpoint\ndata: /messages/?session_id=#{@session}\n\n")
    :inet.setopts(socket, active: true)
    sse_loop(socket)
  end

  defp sse_loop(socket) do
    receive do
      {:event, name, data} ->
        chunk(socket, "event: #{name}\ndata: #{data}\n\n")
        sse_loop(socket)

      {:tcp_closed, _} ->
        :stream

      {:tcp, _, _} ->
        sse_loop(socket)
    end
  end

  defp chunk(socket, data),
    do: :gen_tcp.send(socket, Integer.to_string(byte_size(data), 16) <> "\r\n" <> data <> "\r\n")

  defp reply(socket, status, headers, body) do
    reason = %{
      200 => "OK",
      202 => "Accepted",
      401 => "Unauthorized",
      404 => "Not Found",
      405 => "Method Not Allowed"
    }

    head =
      Enum.map_join(
        [{"content-length", Integer.to_string(byte_size(body))} | headers],
        fn {k, v} -> "#{k}: #{v}\r\n" end
      )

    :gen_tcp.send(socket, "HTTP/1.1 #{status} #{reason[status]}\r\n#{head}\r\n#{body}")
    :keep
  end
end

MCPTestServer.main()
