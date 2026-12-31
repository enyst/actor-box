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
  declared with the client's own schema; a call is acknowledged and left
  to the client (`ActorBox.Agent.ToolCalls`).

  A delegation tool with `sub_agent_scope` (an Agent Profile launch adds
  `{"tools": true}`) offers only the registered sub-agents whose tools the
  agent has, as `TaskToolSet.create` filters them: the recorded entries
  for that offered set.

  `ActorBox.Agent.ToolCalls` runs the calls. Any other spec with parameters, a spec the
  recording could not resolve, MCP tools and the automatic built-ins
  (`vision_inspect`, `condense`) answer `{:error, reason}`. `invoke_skill`
  is attached when an AgentSkills-format skill can be invoked directly.
  """

  alias ActorBox.Agent.Data
  alias ActorBox.Conversations.ClientTools
  alias ActorBox.PyJSON
  alias ActorBox.Profiles.LLMStore
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Migrations
  alias ActorBox.Settings.Store, as: SettingsStore

  @tools Data.get("tools")
  @editor_second_line "\n* State is persistent across command calls and discussions with the user\n"
  @editor_image_line "* If `path` is an image file (.png, .jpg, .jpeg, .gif, .webp, .bmp), `view` displays the image content\n"
  @specs Object.get(@tools, "specs")
  @builtins Object.get(@tools, "builtins")
  @unsupported Object.get(@tools, "unsupported")
  @scoped Object.get(@tools, "scoped")
  @with_params Object.get(@tools, "with_params")
  @scoped_definitions Object.get(@scoped, "definitions")
  @scoped_variants Object.get(@scoped, "variants")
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
    defstruct [:name, :event, :openai, :prompt_guidance, mcp: nil]
  end

  @doc """
  `{:ok, [%Tool{}]}` for an agent's plaintext dump and working directory.
  With `mcp: key`, the MCP tools of conversation `key`'s servers
  (`ActorBox.MCP.Sessions`, started on first use) follow, as
  `add_runtime_tools` adds them (subject to `filter_tools_regex`);
  without it an agent with MCP servers is refused.
  """
  def resolve(agent, working_dir, opts \\ []) do
    specs = Object.get(agent, "tools") || []
    defaults = with_invoke_skill(Object.get(agent, "include_default_tools") || [], agent)
    regex = Object.get(agent, "filter_tools_regex")

    with {:ok, from_specs} <- collect(specs, &spec_tools(&1, parent_tools(specs, defaults))),
         {:ok, from_defaults} <- collect(defaults, &builtin_tools/1),
         {:ok, from_mcp} <- mcp_tools(agent, opts[:mcp], opts[:runtime_mcp] || []) do
      from_specs =
        if is_binary(regex) do
          {:ok, pattern} = Regex.compile("\\A(?:" <> regex <> ")")
          Enum.filter(from_specs, &Regex.match?(pattern, Object.get(&1, "name")))
        else
          from_specs
        end

      from_mcp =
        if is_binary(regex) do
          {:ok, pattern} = Regex.compile("\\A(?:" <> regex <> ")")
          Enum.filter(from_mcp, &Regex.match?(pattern, &1.name))
        else
          from_mcp
        end

      vision = vision_active?(Object.get(agent, "llm"))

      tools =
        (from_specs ++ from_defaults)
        |> Enum.map(&localize(&1, working_dir, vision, opts[:profiles]))
        |> Kernel.++(from_mcp)

      names = Enum.map(tools, & &1.name)

      if length(names) == length(Enum.uniq(names)),
        do: {:ok, tools},
        else: {:error, "Duplicate tool names found: #{inspect(names -- Enum.uniq(names))}"}
    end
  end

  # `InvokeSkillTool` is attached when an AgentSkills-format skill can be
  # invoked directly (`AgentBase._initialize`).
  defp with_invoke_skill(defaults, agent) do
    context = Object.get(agent, "agent_context")

    invocable =
      match?(%Object{}, context) and
        Enum.any?(Object.get(context, "skills") || [], fn s ->
          Object.get(s, "is_agentskills_format") == true and
            Object.get(s, "disable_model_invocation") != true
        end)

    if invocable and "InvokeSkillTool" not in defaults,
      do: defaults ++ ["InvokeSkillTool"],
      else: defaults
  end

  defp mcp_tools(agent, nil, _runtime_added) do
    case Object.get(agent, "mcp_config") do
      %Object{pairs: [_ | _]} -> {:error, "Not implemented in actor-box yet: MCP tools"}
      _ -> {:ok, []}
    end
  end

  defp mcp_tools(agent, key, runtime_added),
    do: ActorBox.MCP.Sessions.tools(key, Object.get(agent, "mcp_config"), runtime_added)

  defp collect(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, tools} -> {:cont, {:ok, acc ++ tools}}
        error -> {:halt, error}
      end
    end)
  end

  defp spec_tools(%Object{} = spec, parent) do
    name = Object.get(spec, "name")
    params = Object.get(spec, "params") || %Object{}
    client = ClientTools.spec(spec)

    cond do
      client != nil ->
        {:ok, [client_tool(client)]}

      Object.has_key?(@scoped_variants, name) and scope_only?(params) ->
        if scope_tools?(params),
          do: scoped_tools(name, parent),
          else: spec_tools(Object.delete(spec, "params"), parent)

      params.pairs != [] and param_variant(name, params) != nil ->
        {:ok, param_variant(name, params)}

      params.pairs != [] ->
        {:error, "Not implemented in actor-box yet: tool parameters (#{name})"}

      Object.has_key?(@specs, name) ->
        {:ok, Object.get(@specs, name)}

      true ->
        {:error, "Not implemented in actor-box yet: the #{name} tool (#{reason(name)})"}
    end
  end

  # A spec the server itself starts with parameters, recorded with them.
  defp param_variant(name, params) do
    (Object.get(@with_params, name) || [])
    |> Enum.find_value(fn variant ->
      if Object.get(variant, "params") == params, do: Object.get(variant, "entries")
    end)
  end

  # The canonical names of the agent's own tools (`_tool_names`).
  defp parent_tools(specs, defaults) do
    (Enum.map(specs, &Object.get(&1, "name")) ++ defaults)
    |> MapSet.new(&Migrations.canonical_tool_name/1)
  end

  # Params holding only a `SubAgentScope` (`extra="forbid"`: `tools` and
  # the ignored `mcp_servers`, both booleans).
  defp scope_only?(%Object{pairs: [{"sub_agent_scope", scope}]}) do
    case scope do
      nil ->
        true

      %Object{pairs: pairs} ->
        Enum.all?(pairs, fn {k, v} -> k in ["tools", "mcp_servers"] and is_boolean(v) end)

      _ ->
        false
    end
  end

  defp scope_only?(_), do: false

  defp scope_tools?(params) do
    case Object.get(params, "sub_agent_scope") do
      %Object{} = scope -> Object.get(scope, "tools") == true
      _ -> false
    end
  end

  # `TaskToolSet.create` with a restricting scope: the sub-agents offered
  # are those whose (non conversation-local) tools the agent has.
  defp scoped_tools(name, parent) do
    key =
      @scoped_definitions
      |> Enum.filter(fn d -> Enum.all?(Object.get(d, "tools"), &MapSet.member?(parent, &1)) end)
      |> Enum.map(&Object.get(&1, "name"))
      |> Enum.sort()
      |> Enum.join(",")

    case Object.get(Object.get(@scoped_variants, name), key) do
      nil -> {:error, "Not implemented in actor-box yet: the #{name} tool for sub-agents #{key}"}
      entries -> {:ok, entries}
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

    # A tool that declares its own `summary` keeps it (no meta-field), as
    # its generated model renders it.
    meta =
      case Object.get(own, "summary") do
        nil -> meta
        field -> Object.put(meta, "summary", rendered(field))
      end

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

  # A client property as pydantic renders the field the SDK made of it:
  # its type (one besides null), an array's items likewise, and its
  # description; constraints are dropped.
  defp rendered(%Object{} = field) do
    type =
      case Object.get(field, "type") do
        types when is_list(types) ->
          case Enum.reject(types, &(&1 == "null")) do
            [one] -> one
            _ -> nil
          end

        other ->
          other
      end

    typed =
      case type do
        "array" ->
          items = Object.get(field, "items")

          [
            type: "array",
            items: if(match?(%Object{}, items), do: rendered_items(items), else: %Object{})
          ]

        t when t in ["string", "integer", "number", "boolean", "object"] ->
          [type: t]

        _ ->
          []
      end

    description = Object.get(field, "description")
    PyJSON.object(typed ++ if(is_binary(description), do: [description: description], else: []))
  end

  defp rendered(_), do: %Object{}

  defp rendered_items(items) do
    items |> rendered() |> Object.delete("description")
  end

  defp without_nones(%Object{pairs: pairs}),
    do: %Object{pairs: Enum.reject(pairs, fn {_, v} -> v == nil end)}

  defp builtin_tools(name) do
    if Object.has_key?(@builtins, name),
      do: {:ok, Object.get(@builtins, name)},
      else: {:error, "Not implemented in actor-box yet: the #{name} tool (#{reason(name)})"}
  end

  defp reason(name), do: Object.get(@unsupported, name) || "not recorded"

  defp localize(entry, working_dir, vision, profiles) do
    marker = Data.working_dir_marker()
    entry = replace(entry, marker, working_dir)

    # FileEditorTool.create: a model with vision is told that `view` shows
    # an image (a line after the description's first two).
    entry =
      if vision and Object.get(entry, "name") == "file_editor",
        do: replace(entry, @editor_second_line, @editor_second_line <> @editor_image_line),
        else: entry

    entry =
      if Object.get(entry, "name") == "switch_llm",
        do: replace(entry, "{profiles}", format_profiles(profiles || profile_names())),
        else: entry

    %Tool{
      name: Object.get(entry, "name"),
      event: Object.get(entry, "event"),
      openai: Object.get(entry, "openai"),
      prompt_guidance: Object.get(entry, "prompt_guidance")
    }
  end

  # LLM.vision_is_active: not disable_vision and the model's supports_vision.
  defp vision_active?(%Object{} = llm) do
    features = ActorBox.LLM.Features.for_llm(llm)

    Object.get(llm, "disable_vision") != true and features != nil and
      Object.get(features, "supports_vision") == true
  end

  defp vision_active?(_llm), do: false

  defp replace(%Object{pairs: pairs}, from, to),
    do: %Object{pairs: Enum.map(pairs, fn {k, v} -> {k, replace(v, from, to)} end)}

  defp replace(list, from, to) when is_list(list), do: Enum.map(list, &replace(&1, from, to))
  defp replace(text, from, to) when is_binary(text), do: String.replace(text, from, to)
  defp replace(other, _from, _to), do: other

  @doc "The saved LLM profiles' names (`get_llm_profile_names`)."
  def profile_names do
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
