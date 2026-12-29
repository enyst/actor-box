defmodule ActorBox.MCP.Client do
  @moduledoc """
  One MCP server, as the SDK's `MCPClient` (FastMCP over the MCP SDK)
  talks to it: on stdio (`stdio_client`), newline-delimited JSON-RPC 2.0
  on the child's stdin and stdout, its stderr left to the server's; or
  over HTTP (`ActorBox.MCP.Remote`): Streamable HTTP (each message
  POSTed, the answer a JSON body or an event stream, the session id and
  the negotiated protocol version sent back on every later request, a GET
  stream opened after the handshake and tried twice, a second apart, and
  DELETE on close) or the older SSE transport (a GET stream whose
  `endpoint` event names where to POST, the answers coming on the stream).

  The child gets the MCP SDK's default environment (`HOME`, `LOGNAME`,
  `PATH`, `SHELL`, `TERM`, `USER` from this process) with the server's
  `env` over it, and runs in its `cwd` when one is given. `connect/2` is
  the `server/discover` probe of the 2026-07-28 protocol (`negotiate_auto`;
  not on SSE, which is legacy only), then, as any answer but a modern
  one makes it, `initialize` (protocol `2025-11-25`, client `fastmcp`
  4.2.0), the `notifications/initialized` notification, then `tools/list`
  page by page. Closing a child closes its stdin, then sends SIGTERM after
  two seconds and SIGKILL two seconds later if it is still there.

  Not ported: the 2026-07-28 protocol itself (a server that answers the
  probe as a modern server is refused), server-to-client requests
  (sampling, roots, elicitation: answered with "Method not found"), and
  `notifications/tools/list_changed`.
  """

  use GenServer

  require Logger

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  @protocol "2025-11-25"
  @modern "2026-07-28"
  @handshake ~w(2024-11-05 2025-03-26 2025-06-18 2025-11-25)
  @client_info PyJSON.object(name: "fastmcp", version: "4.2.0")
  @inherited ~w(HOME LOGNAME PATH SHELL TERM USER)

  @doc """
  Start the server `spec` (a plaintext `MCPServer` dump with a `command`
  or a `url`): `{:ok, pid}` or `{:error, message}` when the command cannot
  be run or the server's configuration is refused.
  """
  def start(spec), do: GenServer.start(__MODULE__, spec)

  @doc """
  Handshake and list the tools: `{:ok, [mcp_tool]}` (`Object`s) or
  `{:error, reason}`. The reason is a message (a JSON-RPC error, the MCP
  SDK's `MCPError`), `{:connection, message}` when the server gave no
  answer (fastmcp's "Client failed to connect"), or `{:exception, type,
  message}` for another exception (an `HTTPStatusError`, a `ValueError`).
  """
  def connect(pid, timeout) do
    GenServer.call(pid, {:connect, timeout}, :infinity)
  catch
    :exit, reason -> {:error, "MCP server stopped: #{inspect(reason)}"}
  end

  @doc """
  `tools/call`: `{:ok, result}` (the `CallToolResult` object), `{:error,
  reason}` (as `connect/2` gives it) or `:timeout`.
  """
  def call_tool(pid, name, arguments, timeout) do
    GenServer.call(pid, {:call_tool, name, arguments, timeout}, :infinity)
  catch
    :exit, _ -> {:error, "Connection closed"}
  end

  @doc "A failure reason as `str(exception)` reads."
  def reason_text(text) when is_binary(text), do: text
  def reason_text({:connection, text}), do: "Client failed to connect: " <> text
  def reason_text({:exception, _type, text}), do: text

  @doc "Stop the server."
  def close(pid) do
    GenServer.stop(pid, :normal, 10_000)
  catch
    :exit, _ -> :ok
  end

  ## Server

  @impl true
  def init(spec) do
    if is_binary(Object.get(spec, "command")), do: init_stdio(spec), else: init_remote(spec)
  end

  defp init_remote(spec) do
    case ActorBox.MCP.Remote.transport(spec) do
      {:ok, transport} ->
        {:ok,
         Map.merge(transport, %{
           session: nil,
           version: nil,
           endpoint: nil,
           connecting: nil,
           get_attempts: 0,
           next: 1,
           pending: %{},
           closed: false
         })}

      {:error, message} ->
        {:stop, message}
    end
  end

  defp init_stdio(spec) do
    case cwd_error(Object.get(spec, "cwd")) do
      nil -> start_stdio(spec)
      message -> {:stop, message}
    end
  end

  # Popen's child changes to `cwd` before it runs the command, so a
  # working directory it cannot enter is the error ahead of any other.
  defp cwd_error(cwd) when is_binary(cwd) do
    repr = ActorBox.Settings.Validators.py_repr(cwd)

    case File.stat(cwd) do
      {:ok, %File.Stat{type: :directory, mode: mode}} ->
        # Search permission (the owner's bit is enough for the usual case).
        if Bitwise.band(mode, 0o111) != 0,
          do: nil,
          else: "[Errno 13] Permission denied: #{repr}"

      {:ok, _} ->
        "[Errno 20] Not a directory: #{repr}"

      {:error, :enotdir} ->
        "[Errno 20] Not a directory: #{repr}"

      {:error, :eacces} ->
        "[Errno 13] Permission denied: #{repr}"

      {:error, _} ->
        "[Errno 2] No such file or directory: #{repr}"
    end
  end

  defp cwd_error(_), do: nil

  defp start_stdio(spec) do
    command = Object.get(spec, "command")

    case executable(command, Object.get(spec, "cwd"), Object.get(spec, "env")) do
      nil ->
        {:stop,
         "[Errno 2] No such file or directory: #{ActorBox.Settings.Validators.py_repr(command)}"}

      exe ->
        options =
          [:binary, :exit_status, :use_stdio, :hide, args: Object.get(spec, "args") || []] ++
            [env: env(Object.get(spec, "env"))] ++
            case Object.get(spec, "cwd") do
              cwd when is_binary(cwd) -> [cd: cwd]
              _ -> []
            end

        port = Port.open({:spawn_executable, exe}, options)
        {:os_pid, os_pid} = Port.info(port, :os_pid)

        {:ok,
         %{
           kind: :stdio,
           port: port,
           os_pid: os_pid,
           buffer: "",
           next: 1,
           pending: %{},
           closed: false
         }}
    end
  end

  @impl true
  def handle_call({:connect, timeout}, from, state) do
    deadline = System.monotonic_time(:millisecond) + round(timeout * 1000)

    case state.kind do
      # The endpoint comes first, on the stream.
      :sse ->
        ActorBox.MCP.Remote.stream(self(), state.url, sse_headers(state), :sse)
        {:noreply, %{state | connecting: {from, deadline}}}

      _ ->
        {:noreply, discover(state, from, deadline)}
    end
  end

  def handle_call({:call_tool, _name, _arguments, _timeout}, _from, %{closed: true} = state),
    do: {:reply, {:error, "Connection closed"}, state}

  def handle_call({:call_tool, name, arguments, timeout}, from, state) do
    id = state.next

    params =
      PyJSON.object(name: name, arguments: arguments, _meta: PyJSON.object(progressToken: id))

    timer = Process.send_after(self(), {:expired, id}, round(timeout * 1000))
    {:noreply, request(state, "tools/call", params, {:call, from, timer})}
  end

  @impl true
  def handle_info({port, {:data, data}}, %{port: port} = state) do
    {lines, rest} = split(state.buffer <> data)
    state = Enum.reduce(lines, %{state | buffer: rest}, &message/2)
    {:noreply, state}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    Logger.info("MCP server exited with status #{status}")

    Enum.each(state.pending, fn {_id, waiting} ->
      reply_error(waiting, "Connection closed")
    end)

    {:noreply, %{state | pending: %{}, closed: true}}
  end

  # Streamable HTTP and SSE.
  def handle_info({:mcp_http, tag, event}, state), do: {:noreply, http_event(tag, event, state)}

  def handle_info(:get_stream, state), do: {:noreply, get_stream(state)}

  def handle_info({:expired, id}, state) do
    case Map.pop(state.pending, id) do
      {{:call, from, _timer}, pending} ->
        GenServer.reply(from, :timeout)
        {:noreply, %{state | pending: pending}}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{kind: :http} = state) do
    if state.session,
      do: ActorBox.MCP.Remote.delete(state.url, http_headers(state, []))

    :ok
  end

  def terminate(_reason, %{kind: :sse}), do: :ok

  def terminate(_reason, state) do
    if not state.closed do
      try do
        Port.close(state.port)
      rescue
        ArgumentError -> :ok
      end

      pid = Integer.to_string(state.os_pid)

      spawn(fn ->
        Process.sleep(2000)

        if alive?(pid) do
          System.cmd("kill", ["-TERM", pid], stderr_to_stdout: true)
          Process.sleep(2000)
          if alive?(pid), do: System.cmd("kill", ["-KILL", pid], stderr_to_stdout: true)
        end
      end)
    end

    :ok
  end

  ## JSON-RPC

  defp request(state, method, params, waiting, extra \\ []) do
    id = state.next

    message =
      if params == nil,
        do: PyJSON.object(jsonrpc: "2.0", id: id, method: method),
        else: PyJSON.object(jsonrpc: "2.0", id: id, method: method, params: params)

    state = %{state | next: id + 1, pending: Map.put(state.pending, id, waiting)}
    send_message(state, message, extra)
    state
  end

  # negotiate_auto: `server/discover` at the newest modern version first
  # (not on SSE, a legacy-only transport).
  defp discover(state, from, deadline) do
    meta =
      PyJSON.object([
        {"io.modelcontextprotocol/protocolVersion", @modern},
        {"io.modelcontextprotocol/clientInfo", @client_info},
        {"io.modelcontextprotocol/clientCapabilities", %Object{}}
      ])

    request(
      state,
      "server/discover",
      PyJSON.object(_meta: meta),
      {:discover, from, deadline, []},
      [{"mcp-protocol-version", @modern}]
    )
  end

  defp initialize(state, from, deadline) do
    params =
      PyJSON.object(protocolVersion: @protocol, capabilities: %Object{}, clientInfo: @client_info)

    request(state, "initialize", params, {:initialize, from, deadline, []})
  end

  defp notify(state, method),
    do: send_message(state, PyJSON.object(jsonrpc: "2.0", method: method))

  defp send_message(state, message, extra \\ [], tag \\ nil)
  defp send_message(%{closed: true}, _message, _extra, _tag), do: :ok

  defp send_message(%{kind: :http} = state, message, extra, tag) do
    ActorBox.MCP.Remote.post(
      self(),
      state.url,
      http_headers(state, extra),
      PyJSON.encode!(message),
      tag || Object.get(message, "id")
    )
  end

  defp send_message(%{kind: :sse} = state, message, _extra, tag) do
    headers =
      state.headers
      |> ActorBox.MCP.Remote.put("accept", "*/*")
      |> ActorBox.MCP.Remote.put("content-type", "application/json")

    ActorBox.MCP.Remote.post(
      self(),
      state.endpoint,
      headers,
      PyJSON.encode!(message),
      tag || Object.get(message, "id")
    )
  end

  defp send_message(state, message, _extra, _tag) do
    Port.command(state.port, PyJSON.encode!(message) <> "\n")
  rescue
    ArgumentError -> :ok
  end

  # _prepare_headers: the configured headers, then the transport's
  # (which win), then the message's own.
  defp http_headers(state, extra) do
    version =
      if state.version && not List.keymember?(extra, "mcp-protocol-version", 0),
        do: [{"mcp-protocol-version", state.version}],
        else: []

    own =
      [{"accept", "application/json, text/event-stream"}, {"content-type", "application/json"}] ++
        if(state.session, do: [{"mcp-session-id", state.session}], else: []) ++ version ++ extra

    Enum.reduce(own, state.headers, fn {k, v}, acc -> ActorBox.MCP.Remote.put(acc, k, v) end)
  end

  defp sse_headers(state),
    do: ActorBox.MCP.Remote.put(state.headers, "accept", "text/event-stream")

  # The GET stream of Streamable HTTP: server-initiated messages, if the
  # server offers one; two attempts, a second apart.
  defp get_stream(%{closed: true} = state), do: state

  defp get_stream(state) do
    ActorBox.MCP.Remote.stream(self(), state.url, http_headers(state, []), :get)
    %{state | get_attempts: state.get_attempts + 1}
  end

  # Only the answer to `initialize` sets the session id.
  defp http_event(tag, {:session, id}, state) do
    case state.pending do
      %{^tag => {:initialize, _, _, _}} -> %{state | session: id}
      _ -> state
    end
  end

  defp http_event(_tag, {:message, msg}, state), do: dispatch(msg, state)

  # The handshake's notification is through: the GET stream (only for a
  # session, as `handle_get_stream` returns without one), then the tools.
  defp http_event(:initialized, :done, %{connecting: {:initialized, from, deadline}} = state) do
    state = %{state | connecting: nil}
    state = if state.kind == :http and state.session, do: get_stream(state), else: state
    request(state, "tools/list", nil, {:list, from, deadline, []})
  end

  defp http_event(:sse, {:event, "endpoint", data}, %{connecting: {from, deadline}} = state) do
    endpoint = URI.merge(state.url, data) |> to_string()

    if origin(endpoint) == origin(state.url) do
      initialize(%{state | endpoint: endpoint, connecting: nil}, from, deadline)
    else
      GenServer.reply(
        from,
        {:error, "Endpoint origin does not match connection origin: #{endpoint}"}
      )

      %{state | connecting: nil}
    end
  end

  defp http_event(tag, {:event, "message", data}, state) when tag in [:sse, :get] do
    case PyJSON.decode(data) do
      {:ok, %Object{} = msg} -> dispatch(msg, state)
      _ -> state
    end
  end

  defp http_event(_tag, {:event, _, _}, state), do: state

  defp http_event(:get, :done, state) do
    if state.get_attempts < 2, do: Process.send_after(self(), :get_stream, 1000)
    state
  end

  defp http_event(:get, _failed, state), do: state

  # The SSE stream: its end closes the connection, a rejection is httpx's
  # HTTPStatusError (`raise_for_status`).
  defp http_event(:sse, event, state) do
    case event do
      :done ->
        sse_closed(state, "Connection closed")

      {:http_status, status, reason} ->
        sse_closed(state, http_status_error(status, reason, state.url))

      {:failed, reason} ->
        sse_closed(state, {:connection, failure(reason)})

      {:status, _} ->
        state

      _ ->
        state
    end
  end

  # An SSE session's POSTs are answered 202, their answers come on the
  # stream.
  defp http_event(_id, {:status, 202}, %{kind: :sse} = state), do: state

  # A request whose POST was rejected: the MCP SDK's stand-in error
  # (`_handle_post_request`), which the probe falls back on.
  defp http_event(id, {:status, status}, state) do
    case Map.pop(state.pending, id) do
      {nil, _} ->
        state

      {waiting, pending} ->
        {code, text} =
          cond do
            status == 202 -> {-32600, "server answered a request with 202 Accepted"}
            status == 404 and state.session == nil -> {-32601, "Not Found"}
            status == 404 -> {-32600, "Session terminated"}
            true -> {-32603, "Server returned an error response"}
          end

        response(
          waiting,
          PyJSON.object(jsonrpc: "2.0", id: id, error: PyJSON.object(code: code, message: text)),
          %{state | pending: pending}
        )
    end
  end

  # No answer at all: the session is dead (fastmcp's `_connection_failure`).
  defp http_event(id, {:failed, reason}, state) do
    case Map.pop(state.pending, id) do
      {nil, _} ->
        state

      {waiting, pending} ->
        reply_error(waiting, {:connection, failure(reason)})
        %{state | pending: pending}
    end
  end

  defp http_event(_tag, _event, state), do: state

  defp sse_closed(state, text) do
    case state.connecting do
      {from, _} -> GenServer.reply(from, {:error, text})
      {:initialized, from, _} -> GenServer.reply(from, {:error, text})
      nil -> :ok
    end

    Enum.each(state.pending, fn {_id, waiting} -> reply_error(waiting, "Connection closed") end)
    %{state | connecting: nil, pending: %{}, closed: true}
  end

  # httpx's text for a request that got no answer.
  defp failure(:econnrefused), do: "All connection attempts failed"
  defp failure(:nxdomain), do: "[Errno -2] Name or service not known"
  defp failure(:closed), do: "Server disconnected without sending a response."
  defp failure(:timeout), do: "timed out"
  defp failure(reason), do: inspect(reason)

  # httpx's HTTPStatusError, as `raise_for_status` words it.
  defp http_status_error(status, reason, url) do
    kind =
      case div(status, 100) do
        1 -> "Informational response"
        3 -> "Redirect response"
        4 -> "Client error"
        5 -> "Server error"
        _ -> "Invalid status code"
      end

    {:exception, "HTTPStatusError",
     "#{kind} '#{status} #{reason}' for url '#{url}'\nFor more information check: https://developer.mozilla.org/en-US/docs/Web/HTTP/Status/#{status}"}
  end

  defp origin(url) do
    uri = URI.parse(url)
    {uri.scheme, uri.host, uri.port}
  end

  defp split(buffer) do
    parts = String.split(buffer, "\n")
    {Enum.drop(parts, -1), List.last(parts)}
  end

  defp message(line, state) do
    case PyJSON.decode(String.trim(line)) do
      {:ok, %Object{} = msg} -> dispatch(msg, state)
      _ -> state
    end
  end

  defp dispatch(msg, state) do
    id = Object.get(msg, "id")

    cond do
      Object.has_key?(msg, "method") and id != nil ->
        # A request from the server (sampling, roots, elicitation, ping).
        answer =
          if Object.get(msg, "method") == "ping",
            do: PyJSON.object(jsonrpc: "2.0", id: id, result: %Object{}),
            else:
              PyJSON.object(
                jsonrpc: "2.0",
                id: id,
                error: PyJSON.object(code: -32601, message: "Method not found")
              )

        send_message(state, answer, [], :answer)
        state

      Object.has_key?(msg, "method") ->
        state

      true ->
        case Map.pop(state.pending, id) do
          {nil, _} -> state
          {waiting, pending} -> response(waiting, msg, %{state | pending: pending})
        end
    end
  end

  # Any error falls back to the handshake but -32022 naming no handshake
  # version; an answer is modern only when it names a modern version.
  defp response({:discover, from, deadline, _}, msg, state) do
    case Object.get(msg, "error") do
      nil ->
        versions =
          with %Object{} = result <- Object.get(msg, "result"),
               list when is_list(list) <- Object.get(result, "supportedVersions"),
               do: list,
               else: (_ -> [])

        if @modern in versions do
          GenServer.reply(
            from,
            {:error, "Not implemented in actor-box yet: the #{@modern} MCP protocol"}
          )

          state
        else
          initialize(state, from, deadline)
        end

      error ->
        supported =
          with %Object{} <- error,
               -32022 <- Object.get(error, "code"),
               %Object{} = data <- Object.get(error, "data"),
               list when is_list(list) <- Object.get(data, "supported"),
               do: list,
               else: (_ -> nil)

        if supported != nil and not Enum.any?(supported, &(&1 in @handshake)) do
          GenServer.reply(from, {:error, error_text(error)})
          state
        else
          initialize(state, from, deadline)
        end
    end
  end

  defp response({:initialize, from, deadline, _}, msg, state) do
    case Object.get(msg, "error") do
      nil ->
        version =
          with %Object{} = result <- Object.get(msg, "result"),
               v when is_binary(v) <- Object.get(result, "protocolVersion"),
               do: v,
               else: (_ -> @protocol)

        state = if state.kind == :http, do: %{state | version: version}, else: state

        if state.kind == :stdio do
          notify(state, "notifications/initialized")
          request(state, "tools/list", nil, {:list, from, deadline, []})
        else
          # Over HTTP the tools are listed once the notification's POST is
          # answered, as the session's writes are sent in order.
          send_message(
            state,
            PyJSON.object(jsonrpc: "2.0", method: "notifications/initialized"),
            [],
            :initialized
          )

          %{state | connecting: {:initialized, from, deadline}}
        end

      error ->
        GenServer.reply(from, {:error, error_text(error)})
        state
    end
  end

  defp response({:list, from, deadline, acc}, msg, state) do
    case Object.get(msg, "error") do
      nil ->
        result = Object.get(msg, "result") || %Object{}
        acc = acc ++ (Object.get(result, "tools") || [])

        case Object.get(result, "nextCursor") do
          cursor when is_binary(cursor) ->
            request(
              state,
              "tools/list",
              PyJSON.object(cursor: cursor),
              {:list, from, deadline, acc}
            )

          _ ->
            GenServer.reply(from, {:ok, acc})
            state
        end

      error ->
        GenServer.reply(from, {:error, error_text(error)})
        state
    end
  end

  defp response({:call, from, timer}, msg, state) do
    Process.cancel_timer(timer)

    case Object.get(msg, "error") do
      nil -> GenServer.reply(from, {:ok, Object.get(msg, "result") || %Object{}})
      error -> GenServer.reply(from, {:error, error_text(error)})
    end

    state
  end

  defp reply_error({:call, from, timer}, text) do
    Process.cancel_timer(timer)
    GenServer.reply(from, {:error, text})
  end

  defp reply_error({_, from, _, _}, text), do: GenServer.reply(from, {:error, text})

  defp error_text(%Object{} = error), do: to_string(Object.get(error, "message") || "")
  defp error_text(other), do: inspect(other)

  ## The child

  # Popen's lookup: a bare name is searched on the child's own PATH (the
  # server's env PATH when it sets one, else this process's), each entry
  # an executable file; a name with a slash is taken as it is.
  defp executable(command, cwd, extra) when is_binary(command) do
    if String.contains?(command, "/") do
      path = Path.expand(command, cwd || File.cwd!())
      if File.regular?(path), do: String.to_charlist(path)
    else
      search =
        case extra do
          %Object{} -> Object.get(extra, "PATH")
          _ -> nil
        end || System.get_env("PATH") || "/bin:/usr/bin"

      search
      |> to_string()
      |> String.split(":")
      |> Enum.map(
        &Path.expand(Path.join(if(&1 == "", do: ".", else: &1), command), cwd || File.cwd!())
      )
      |> Enum.find(&executable_file?/1)
      |> case do
        nil -> nil
        path -> String.to_charlist(path)
      end
    end
  end

  defp executable(_command, _cwd, _extra), do: nil

  defp executable_file?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _ -> false
    end
  end

  # The MCP SDK's default environment with the server's env over it; the
  # rest of this process's environment is unset in the child.
  defp env(extra) do
    extra = if match?(%Object{}, extra), do: extra.pairs, else: []
    keep = MapSet.new(@inherited ++ Enum.map(extra, &elem(&1, 0)))

    unset =
      for {k, _} <- System.get_env(),
          not MapSet.member?(keep, k),
          do: {String.to_charlist(k), false}

    set = for {k, v} <- extra, do: {String.to_charlist(k), String.to_charlist(to_string(v))}
    unset ++ set
  end

  defp alive?(pid) do
    match?({_, 0}, System.cmd("kill", ["-0", pid], stderr_to_stdout: true))
  end
end
