defmodule ActorBox.MCP.Client do
  @moduledoc """
  One MCP server on stdio, as the SDK's `MCPClient` (FastMCP over the MCP
  SDK's `stdio_client`) talks to it: newline-delimited JSON-RPC 2.0 on the
  child's stdin and stdout, its stderr left to the server's.

  The child gets the MCP SDK's default environment (`HOME`, `LOGNAME`,
  `PATH`, `SHELL`, `TERM`, `USER` from this process) with the server's
  `env` over it, and runs in its `cwd` when one is given. `connect/2` is
  `initialize` (protocol `2025-11-25`, client `fastmcp` 4.2.0), the
  `notifications/initialized` notification, then `tools/list` page by
  page. Closing closes the child's stdin, then sends SIGTERM after two
  seconds and SIGKILL two seconds later if it is still there.

  Not ported: FastMCP's `server/discover` probe of the 2026-07-28
  protocol (sent before `initialize`; a server that answers it is spoken
  to in that protocol), server-to-client requests (sampling, roots,
  elicitation: answered with "Method not found"), and
  `notifications/tools/list_changed`.
  """

  use GenServer

  require Logger

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  @protocol "2025-11-25"
  @client_info PyJSON.object(name: "fastmcp", version: "4.2.0")
  @inherited ~w(HOME LOGNAME PATH SHELL TERM USER)

  @doc """
  Start the server `spec` (a plaintext `MCPServer` dump with a `command`):
  `{:ok, pid}` or `{:error, message}` when the command cannot be run.
  """
  def start(spec), do: GenServer.start(__MODULE__, spec)

  @doc "Handshake and list the tools: `{:ok, [mcp_tool]}` (`Object`s) or `{:error, message}`."
  def connect(pid, timeout) do
    GenServer.call(pid, {:connect, timeout}, :infinity)
  catch
    :exit, reason -> {:error, "MCP server stopped: #{inspect(reason)}"}
  end

  @doc """
  `tools/call`: `{:ok, result}` (the `CallToolResult` object), `{:error,
  message}` (a JSON-RPC error or a closed server) or `:timeout`.
  """
  def call_tool(pid, name, arguments, timeout) do
    GenServer.call(pid, {:call_tool, name, arguments, timeout}, :infinity)
  catch
    :exit, _ -> {:error, "Connection closed"}
  end

  @doc "Stop the server."
  def close(pid) do
    GenServer.stop(pid, :normal, 10_000)
  catch
    :exit, _ -> :ok
  end

  ## Server

  @impl true
  def init(spec) do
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
        {:ok, %{port: port, os_pid: os_pid, buffer: "", next: 1, pending: %{}, closed: false}}
    end
  end

  @impl true
  def handle_call({:connect, timeout}, from, state) do
    params =
      PyJSON.object(protocolVersion: @protocol, capabilities: %Object{}, clientInfo: @client_info)

    deadline = System.monotonic_time(:millisecond) + round(timeout * 1000)
    {:noreply, request(state, "initialize", params, {:initialize, from, deadline, []})}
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

  defp request(state, method, params, waiting) do
    id = state.next
    send_message(state, PyJSON.object(jsonrpc: "2.0", id: id, method: method, params: params))
    %{state | next: id + 1, pending: Map.put(state.pending, id, waiting)}
  end

  defp notify(state, method),
    do: send_message(state, PyJSON.object(jsonrpc: "2.0", method: method))

  defp send_message(%{closed: true}, _message), do: :ok

  defp send_message(state, message) do
    Port.command(state.port, PyJSON.encode!(message) <> "\n")
  rescue
    ArgumentError -> :ok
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

        send_message(state, answer)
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

  defp response({:initialize, from, deadline, _}, msg, state) do
    case Object.get(msg, "error") do
      nil ->
        notify(state, "notifications/initialized")
        request(state, "tools/list", %Object{}, {:list, from, deadline, []})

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
