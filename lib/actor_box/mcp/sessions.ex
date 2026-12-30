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

  Servers added at run time (`add/3`, `LocalConversation.add_mcp_servers`)
  join a conversation whose servers have started; their tools are always
  named `{server}_{tool}`, also when the conversation is reopened (the
  state's `runtime_mcp_servers`), and only the other servers count for
  the prefix rule.

  Not ported: the agent server's one-second startup budget (a server that
  answers later joins before the first step but is missing from the
  `SystemPromptEvent`; here every server is waited for, up to 30
  seconds), OAuth for servers over HTTP (refused) and
  `tools/list_changed`.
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
  not ported. The servers are started on the first call, which also marks
  the conversation's agent ready for `add/3` (with no servers too).
  `runtime_added` names the servers added at run time.
  """
  def tools(key, mcp_config, runtime_added \\ [])

  def tools(key, mcp_config, runtime_added) do
    pairs = if match?(%Object{}, mcp_config), do: mcp_config.pairs, else: []
    servers = Enum.reject(pairs, fn {_, s} -> disabled?(s) end)

    case Enum.find(servers, fn {_, s} -> oauth?(s) end) do
      nil ->
        # Only the enabled servers count (a failing one too), and of those
        # only the ones configured before the conversation started.
        configured = Enum.reject(servers, fn {name, _} -> name in runtime_added end)
        {:ok, started(key, servers, length(configured) > 1, runtime_added)}

      {name, _} ->
        {:error, "Not implemented in actor-box yet: the MCP server #{name} (OAuth is not ported)"}
    end
  end

  @doc "Whether conversation `key`'s servers have started (`_agent_ready`)."
  def ready?(key), do: :ets.member(@table, {:tools, key})

  @doc """
  The names of conversation `key`'s servers whose startup failed (adding
  one of them again retries it).
  """
  def failed(key) do
    for {{:failed, ^key, name}} <- :ets.match_object(@table, {{:failed, key, :_}}), do: name
  end

  @doc """
  Start servers added at run time to conversation `key`, whose servers
  have started: `{:ok, tools}` with every tool named `{server}_{tool}`,
  or `{:error, message}` naming the first server that did not start (the
  others started are closed and nothing is added). Disabled servers are
  not started. `mask` masks secrets in the failure's reason.
  """
  def start_added(_key, servers, mask \\ & &1) do
    servers = Enum.reject(servers, fn {_, s} -> disabled?(s) end)

    case Enum.find(servers, fn {_, s} -> oauth?(s) end) do
      {name, _} ->
        {:error, "Not implemented in actor-box yet: the MCP server #{name} (OAuth is not ported)"}

      nil ->
        results =
          servers
          |> Enum.map(fn {name, spec} -> {name, Task.async(fn -> connect(name, spec) end)} end)
          |> Enum.map(fn {name, task} -> {name, Task.await(task, :infinity)} end)

        case Enum.find(results, &match?({_, {:error, _}}, &1)) do
          nil ->
            clients = for {name, {:ok, pid, _}} <- results, do: {name, pid}
            entries = Enum.flat_map(results, fn {_, {:ok, _, entries}} -> entries end)
            {:ok, {clients, rename(entries, true)}}

          {name, {:error, reason}} ->
            for {_, {:ok, pid, _}} <- results, do: Client.close(pid)
            {:error, "Could not start MCP server #{name}: #{failure_reason(reason, mask)}"}
        end
    end
  end

  @doc """
  Add what `start_added/3` started to conversation `key`'s tools
  (`add_runtime_tools`): `:ok`, or `{:error, message}` when two of the new
  tools share a name or one takes the name of a tool the agent has
  (`agent_tools`, its MCP tools among them); the servers are then closed.
  Only the tools the agent's `filter_tools_regex` keeps count (`regex`,
  nil for none), as `add_runtime_tools` drops the others first.
  """
  def install(key, {clients, tools}, names, agent_tools \\ [], regex \\ nil) do
    :global.trans({__MODULE__, key}, fn ->
      current =
        with [{_, tools}] <- :ets.lookup(@table, {:tools, key}), do: tools, else: (_ -> [])

      kept = kept_by(regex)
      taken = MapSet.new(Enum.filter(Enum.map(current, & &1.name), kept) ++ agent_tools)
      new = tools |> Enum.map(& &1.name) |> Enum.filter(kept)

      case {new -- Enum.uniq(new), Enum.filter(new, &MapSet.member?(taken, &1))} do
        {[_ | _] = twice, _} ->
          for {_, pid} <- clients, do: Client.close(pid)
          {:error, "Duplicate runtime tool names found: " <> py_set(twice)}

        {[], []} ->
          for {name, pid} <- clients, do: :ets.insert(@table, {{:client, key, name}, pid})

          for name <- names, do: :ets.delete(@table, {:failed, key, name})
          :ets.insert(@table, {{:tools, key}, current ++ tools})
          :ok

        {[], conflicts} ->
          for {_, pid} <- clients, do: Client.close(pid)
          {:error, "Duplicate tool names found: " <> py_set(conflicts)}
      end
    end)
  end

  defp kept_by(regex) when is_binary(regex) do
    {:ok, pattern} = Regex.compile("\\A(?:" <> regex <> ")")
    &Regex.match?(pattern, &1)
  end

  defp kept_by(_), do: fn _ -> true end

  @doc "Close what `start_added/3` started."
  def discard({clients, _tools}) do
    for {_, pid} <- clients, do: Client.close(pid)
    :ok
  end

  defp py_set(names),
    do: "{" <> Enum.map_join(Enum.uniq(names), ", ", &("'" <> &1 <> "'")) <> "}"

  # `_mcp_start_failure_reason`: the first line of the failure, its
  # secrets masked.
  defp failure_reason(reason, mask) do
    text = Client.reason_text(reason) |> String.trim()
    line = text |> String.split(["\r\n", "\n", "\r"]) |> List.first()
    mask.(if line in [nil, ""], do: "Exception", else: line)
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

  defp started(key, servers, prefix_configured, runtime_added) do
    :global.trans({__MODULE__, key}, fn ->
      case :ets.lookup(@table, {:tools, key}) do
        [{_, tools}] ->
          tools

        [] ->
          tools =
            servers
            |> Enum.map(fn {name, spec} ->
              {name, Task.async(fn -> start_server(key, name, spec) end)}
            end)
            |> Enum.map(fn {name, task} -> {name, Task.await(task, :infinity)} end)
            |> Enum.flat_map(fn {name, tools} ->
              rename(tools, prefix_configured or name in runtime_added)
            end)

          :ets.insert(@table, {{:tools, key}, tools})
          tools
      end
    end)
  end

  defp start_server(key, name, spec) do
    case connect(name, spec) do
      {:ok, pid, entries} ->
        :ets.insert(@table, {{:client, key, name}, pid})
        entries

      {:error, reason} ->
        :ets.insert(@table, {{:failed, key, name}})
        warn(name, Client.reason_text(reason))
        []
    end
  end

  # One server started and its tools listed: `{:ok, pid, [{name, pid,
  # tool}]}` or `{:error, reason}`.
  defp connect(name, spec) do
    case Client.start(spec) do
      {:ok, pid} ->
        task = Task.async(fn -> Client.connect(pid, @start_timeout) end)

        case Task.yield(task, round(@start_timeout * 1000)) || Task.shutdown(task) do
          {:ok, {:ok, mcp_tools}} ->
            {:ok, pid, Enum.map(mcp_tools, &{name, pid, Tool.normalize(&1)})}

          other ->
            Client.close(pid)

            {:error, with({:ok, {:error, reason}} <- other, do: reason, else: (_ -> "timed out"))}
        end

      {:error, reason} ->
        {:error, {:connection, reason}}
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
    :ets.match_delete(@table, {{:failed, key, :_}})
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
