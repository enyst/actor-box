defmodule ActorBox.Agent.Tools do
  @moduledoc """
  The tools an agent declares to the model, as `AgentBase._initialize`
  resolves them: each spec of `agent.tools` (in order, parameters none),
  filtered by `filter_tools_regex`, then the built-in classes of
  `include_default_tools`. Each tool is the SDK's own definition, recorded
  by `scripts/fixtures/gen_agent_data.py` (`ActorBox.Agent.Data`) with the
  working directory as a marker: `event` is the `SystemPromptEvent`'s entry,
  `openai` the Chat Completions function the request declares (security
  risk and summary included), `prompt_guidance` its prompt section.

  `switch_llm` lists the saved LLM profiles, read when the agent starts, as
  `SwitchLLMTool.create` does.

  A client tool (`client_tools` of the start request, `ClientTool`) is
  declared with the client's own schema. Running one is not ported.

  `ActorBox.Agent.ToolCalls` runs the calls. A spec with parameters, a spec the
  recording could not resolve, MCP tools and the automatic built-ins
  (`invoke_skill`, `vision_inspect`, `condense`) answer `{:error, reason}`.
  """

  alias ActorBox.Agent.Data
  alias ActorBox.Conversations.ClientTools
  alias ActorBox.PyJSON
  alias ActorBox.Profiles.LLMStore
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Store, as: SettingsStore

  @tools Data.get("tools")
  @specs Object.get(@tools, "specs")
  @builtins Object.get(@tools, "builtins")
  @unsupported Object.get(@tools, "unsupported")
  # The SDK's meta fields as every tool declares them (the terminal's).
  @meta_properties (
                     [terminal | _] = Object.get(@specs, "terminal")

                     props =
                       terminal
                       |> Object.get("openai")
                       |> Object.get("function")
                       |> Object.get("parameters")
                       |> Object.get("properties")

                     PyJSON.object(
                       security_risk: Object.get(props, "security_risk"),
                       summary: Object.get(props, "summary")
                     )
                   )

  defmodule Tool do
    @moduledoc "A resolved tool definition."
    defstruct [:name, :event, :openai, :prompt_guidance]
  end

  @doc "`{:ok, [%Tool{}]}` for an agent's plaintext dump and working directory."
  def resolve(agent, working_dir) do
    specs = Object.get(agent, "tools") || []
    defaults = Object.get(agent, "include_default_tools") || []
    regex = Object.get(agent, "filter_tools_regex")

    with :ok <- no_mcp(agent),
         {:ok, from_specs} <- collect(specs, &spec_tools/1),
         {:ok, from_defaults} <- collect(defaults, &builtin_tools/1) do
      from_specs =
        if is_binary(regex) do
          {:ok, pattern} = Regex.compile("\\A(?:" <> regex <> ")")
          Enum.filter(from_specs, &Regex.match?(pattern, Object.get(&1, "name")))
        else
          from_specs
        end

      tools =
        (from_specs ++ from_defaults)
        |> Enum.map(&localize(&1, working_dir))

      names = Enum.map(tools, & &1.name)

      if length(names) == length(Enum.uniq(names)),
        do: {:ok, tools},
        else: {:error, "Duplicate tool names found: #{inspect(names -- Enum.uniq(names))}"}
    end
  end

  defp no_mcp(agent) do
    case Object.get(agent, "mcp_config") do
      %Object{pairs: [_ | _]} -> {:error, "Not implemented in actor-box yet: MCP tools"}
      _ -> :ok
    end
  end

  defp collect(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, tools} -> {:cont, {:ok, acc ++ tools}}
        error -> {:halt, error}
      end
    end)
  end

  defp spec_tools(%Object{} = spec) do
    name = Object.get(spec, "name")
    params = Object.get(spec, "params") || %Object{}
    client = ClientTools.spec(spec)

    cond do
      client != nil ->
        {:ok, [client_tool(client)]}

      params.pairs != [] ->
        {:error, "Not implemented in actor-box yet: tool parameters (#{name})"}

      Object.has_key?(@specs, name) ->
        {:ok, Object.get(@specs, name)}

      true ->
        {:error, "Not implemented in actor-box yet: the #{name} tool (#{reason(name)})"}
    end
  end

  # ClientTool: the client's schema as given, the SDK's `security_risk`
  # (unless the client says the tool is read-only) and `summary` first.
  defp client_tool(spec) do
    name = Object.get(spec, "name")
    schema = Object.get(spec, "parameters")
    annotations = Object.get(spec, "annotations")

    read_only? =
      match?(%Object{}, annotations) and Object.get(annotations, "readOnlyHint") == true

    meta =
      if read_only?,
        do: Object.delete(@meta_properties, "security_risk"),
        else: @meta_properties

    own = Object.get(schema, "properties") || %Object{}
    rest = Enum.reject(own.pairs, fn {k, _} -> Object.has_key?(meta, k) end)

    parameters =
      schema
      |> Object.put_new("type", "object")
      |> Object.put("properties", %Object{pairs: meta.pairs ++ rest})

    event =
      [
        description: Object.get(spec, "description"),
        action_type: "ClientAction_" <> name,
        observation_type: "ClientToolObservation"
      ] ++
        if(match?(%Object{}, annotations),
          do: [annotations: without_nones(annotations)],
          else: []
        ) ++
        [client_tool_name: name, input_schema: schema, kind: "ClientTool", title: name]

    function =
      PyJSON.object(
        name: name,
        description: Object.get(spec, "description"),
        parameters: parameters
      )

    PyJSON.object(
      name: name,
      event: PyJSON.object(event),
      openai: PyJSON.object(type: "function", function: function),
      prompt_guidance: nil
    )
  end

  defp without_nones(%Object{pairs: pairs}),
    do: %Object{pairs: Enum.reject(pairs, fn {_, v} -> v == nil end)}

  defp builtin_tools(name) do
    if Object.has_key?(@builtins, name),
      do: {:ok, Object.get(@builtins, name)},
      else: {:error, "Not implemented in actor-box yet: the #{name} tool (#{reason(name)})"}
  end

  defp reason(name), do: Object.get(@unsupported, name) || "not recorded"

  defp localize(entry, working_dir) do
    marker = Data.working_dir_marker()
    entry = replace(entry, marker, working_dir)

    entry =
      if Object.get(entry, "name") == "switch_llm",
        do: replace(entry, "{profiles}", format_profiles(profile_names())),
        else: entry

    %Tool{
      name: Object.get(entry, "name"),
      event: Object.get(entry, "event"),
      openai: Object.get(entry, "openai"),
      prompt_guidance: Object.get(entry, "prompt_guidance")
    }
  end

  defp replace(%Object{pairs: pairs}, from, to),
    do: %Object{pairs: Enum.map(pairs, fn {k, v} -> {k, replace(v, from, to)} end)}

  defp replace(list, from, to) when is_list(list), do: Enum.map(list, &replace(&1, from, to))
  defp replace(text, from, to) when is_binary(text), do: String.replace(text, from, to)
  defp replace(other, _from, _to), do: other

  defp profile_names do
    case LLMStore.list_summaries(LLMStore.new(SettingsStore.default_dir())) do
      {:ok, summaries} -> Enum.map(summaries, &summary_name/1)
      _ -> []
    end
  rescue
    _ -> []
  end

  defp summary_name(%{name: name}), do: name
  defp summary_name(%Object{} = summary), do: Object.get(summary, "name")

  defp format_profiles([]), do: "- No saved LLM profiles are currently available."

  defp format_profiles(names),
    do: names |> Enum.sort() |> Enum.map_join("\n", &"- #{&1}")
end
