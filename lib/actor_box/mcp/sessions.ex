defmodule ActorBox.MCP.Sessions do
  @moduledoc """
  The conversations' MCP servers, as `LocalConversation._runtime_mcp_tools`
  starts them when the agent gets ready: the enabled servers of the
  agent's `mcp_config`, each its own connection, started side by side.
  A server that cannot start or list its tools within 30 seconds costs
  only its own tools (a warning names it). With more than one enabled
  server every tool is named `{server}_{tool}` (the server still calls it
  by its own name).

  A conversation's servers live until it is archived, deleted or the
  server stops (`close/1`).

  Not ported: the agent server's one-second startup budget (a server that
  answers later joins before the first step but is missing from the
  `SystemPromptEvent`; here every server is waited for, up to 30
  seconds), OAuth for servers over HTTP (refused), servers added at run
  time, and `tools/list_changed`.
  """

  use GenServer

  require Logger

  alias ActorBox.MCP.{Client, Tool}
  alias ActorBox.PyJSON.Object

  @table __MODULE__
  @start_timeout 30.0
  @call_timeout 300

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  The MCP tools of conversation `key` for `mcp_config` (a plaintext dump):
  `{:ok, [%ActorBox.Agent.Tools.Tool{}]}` or `{:error, reason}` for what is
  not ported. The servers are started on the first call.
  """
  def tools(_key, nil), do: {:ok, []}

  def tools(key, %Object{} = mcp_config) do
    servers = Enum.reject(mcp_config.pairs, fn {_, s} -> disabled?(s) end)

    cond do
      servers == [] ->
        {:ok, []}

      oauth = Enum.find(servers, fn {_, s} -> oauth?(s) end) ->
        {:error,
         "Not implemented in actor-box yet: the MCP server #{elem(oauth, 0)} (OAuth is not ported)"}

      true ->
        # Only the enabled servers count (a failing one too).
        {:ok, started(key, servers, length(servers) > 1)}
    end
  end

  defp oauth?(server) do
    case Object.get(server, "auth") do
      %Object{} = auth -> Object.get(auth, "strategy") == "oauth2"
      "oauth" -> true
      _ -> false
    end
  end

  defp disabled?(%Object{} = server), do: Object.get(server, "enabled") == false
  defp disabled?(_), do: true

  defp started(key, servers, prefixed) do
    :global.trans({__MODULE__, key}, fn ->
      case :ets.lookup(@table, {:tools, key}) do
        [{_, tools}] ->
          tools

        [] ->
          tools =
            servers
            |> Enum.map(fn {name, spec} ->
              Task.async(fn -> start_server(key, name, spec) end)
            end)
            |> Enum.map(&Task.await(&1, :infinity))
            |> Enum.flat_map(fn tools -> rename(tools, prefixed) end)

          :ets.insert(@table, {{:tools, key}, tools})
          tools
      end
    end)
  end

  defp start_server(key, name, spec) do
    case Client.start(spec) do
      {:ok, pid} ->
        task = Task.async(fn -> Client.connect(pid, @start_timeout) end)

        case Task.yield(task, round(@start_timeout * 1000)) || Task.shutdown(task) do
          {:ok, {:ok, mcp_tools}} ->
            :ets.insert(@table, {{:client, key, name}, pid})
            Enum.map(mcp_tools, &{name, pid, Tool.normalize(&1)})

          other ->
            Client.close(pid)
            reason = with {:ok, {:error, message}} <- other, do: message, else: (_ -> "timed out")
            warn(name, reason)
            []
        end

      {:error, reason} ->
        warn(name, reason)
        []
    end
  end

  defp warn(name, reason),
    do:
      Logger.warning(
        "MCP server startup failed for #{name}; continuing without its tools: #{inspect(reason)}"
      )

  defp rename(entries, prefixed) do
    for {server, pid, mcp_tool} <- entries do
      own = Object.get(mcp_tool, "name")
      name = if prefixed, do: "#{server}_#{own}", else: own
      shown = Tool.rename(mcp_tool, name)

      %ActorBox.Agent.Tools.Tool{
        name: name,
        event: Tool.event(shown),
        openai: Tool.openai(shown),
        prompt_guidance: nil,
        mcp: %{client: pid, server_tool: own, mcp_tool: shown}
      }
    end
  end

  @doc """
  Run conversation `key`'s MCP tool `name` with `arguments`
  (`MCPToolExecutor`): its `MCPToolObservation`. A failure is an error
  observation, as the executor gives it; a call is given 300 seconds.
  (Secrets in the output are masked with every observation's.)
  """
  def call(key, name, arguments) do
    tools = with [{_, tools}] <- :ets.lookup(@table, {:tools, key}), do: tools, else: (_ -> [])

    case Enum.find(tools, &(&1.name == name)) do
      nil ->
        Tool.error(
          name,
          "MCP client not connected for tool '#{name}'. The client has been closed and cannot be reconnected."
        )

      tool ->
        case Client.call_tool(tool.mcp.client, tool.mcp.server_tool, arguments, @call_timeout) do
          {:ok, result} ->
            Tool.observation(name, result)

          :timeout ->
            Tool.error(
              name,
              "MCP tool '#{name}' timed out after #{@call_timeout} seconds. The tool server may be unresponsive or the operation is taking too long. Consider retrying or using an alternative approach."
            )

          {:error, reason} ->
            Tool.error(name, "Error calling MCP tool #{name}: #{Client.reason_text(reason)}")
        end
    end
  end

  @doc "Stop conversation `key`'s servers."
  def close(key) do
    for {{:client, ^key, _}, pid} <- :ets.match_object(@table, {{:client, key, :_}, :_}),
        do: Client.close(pid)

    :ets.match_delete(@table, {{:client, key, :_}, :_})
    :ets.delete(@table, {:tools, key})
    :ok
  end

  ## Server

  @impl true
  def init(nil) do
    Process.flag(:trap_exit, true)
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, nil}
  end

  @impl true
  def terminate(_reason, _state) do
    for {{:client, _, _}, pid} <- :ets.match_object(@table, {{:client, :_, :_}, :_}),
        do: Client.close(pid)

    :ok
  end
end
