# A small MCP server on stdio (newline-delimited JSON-RPC 2.0), for the
# differential tests: Python's SDK and actor-box both spawn it. It logs
# every message it receives to $MCP_LOG (one JSON line each) when set.
# Tools: echo (text), add (structured), picture (an image), fail (an
# error result), slow (sleeps `seconds`).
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

  def main do
    loop()
  end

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

  defp handle(%{"id" => id, "method" => method} = msg),
    do: reply(id, result(method, msg["params"] || %{}))

  defp handle(_notification), do: :ok

  defp result("initialize", params) do
    {:ok,
     %{
       "protocolVersion" => params["protocolVersion"],
       "capabilities" => %{"tools" => %{"listChanged" => false}},
       "serverInfo" => %{"name" => "actor-box-test", "version" => "1.0.0"}
     }}
  end

  defp result("ping", _), do: {:ok, %{}}
  defp result("tools/list", _), do: {:ok, %{"tools" => @tools}}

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

  defp result("tools/call", %{"name" => name}), do: {:error, -32602, "Unknown tool: " <> name}
  defp result(method, _), do: {:error, -32601, "Method not found: " <> method}

  defp reply(id, {:ok, result}),
    do: send_line(%{"jsonrpc" => "2.0", "id" => id, "result" => result})

  defp reply(id, {:error, code, message}),
    do:
      send_line(%{
        "jsonrpc" => "2.0",
        "id" => id,
        "error" => %{"code" => code, "message" => message}
      })

  defp send_line(map), do: IO.write(JSON.encode!(map) <> "\n")
end

MCPTestServer.main()
