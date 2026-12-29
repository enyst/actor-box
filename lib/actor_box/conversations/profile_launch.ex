defmodule ActorBox.Conversations.ProfileLaunch do
  @moduledoc """
  A start request's Agent Profile (`agent_profile_id`) resolved as the
  SDK's `launch.resolve` resolves it with the Python server's stores
  (`launch.server_launch_stores`):

  - the profile loaded by id from the agent-profile store (404 when no
    profile has it);
  - an OpenHands profile: its LLM profile (or the one the launch picks,
    `agent_launch_additions.selected_llm_profile_ref` / `llm_profile_ref`,
    which must be one the profile offers) loaded from the LLM-profile
    store with its provider connection applied, `stream` on, the picked
    reasoning effort; the server's MCP servers filtered by
    `mcp_server_refs`; the meta-profile and the LLM profiles it routes to;
    then the `OpenHandsAgentSettings` `_build_openhands_settings` builds
    (an `AgentContext` with the skill catalog, `load_project_skills`,
    `disabled_skills`; the server's critic key);
  - dangling references reported together
    (`UnresolvedProfileReferences`, a 422).

  The answer carries the `LaunchedAgentProfile` the conversation records.

  Not ported (501): ACP profiles, a profile with more than one LLM route
  (a `RouterLLM`), marketplaces the conversation would auto-load. The skill
  catalog is the user and public skills (`ActorBox.Skills.Loader`).
  """

  alias ActorBox.{FileLock, PyErrors, PyJSON}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Profiles.{AgentStore, LLMStore, MetaStore}
  alias ActorBox.Secrets.Egress
  alias ActorBox.Settings.{Migrations, Model, Validators}
  alias ActorBox.Settings.Store, as: SettingsStore
  alias ActorBox.Skills.Loader, as: SkillLoader

  @schema_version 11
  @delegation ~w(task_tool_set workflow_tool_set workflow)

  @doc """
  `{:ok, %{settings: agent_settings, raw: raw, launched: launched_profile}}`
  or `{:error, answer}`. `raw` holds what the profile file gave for the
  fields whose being set changes the agent (the condenser).
  """
  def resolve(profile_id, additions, settings, cipher) do
    profile_dir = SettingsStore.default_dir()
    settings = settings || defaults()
    selected = selected_ref(additions)
    effort = additions && Model.get(additions, "selected_reasoning_effort")

    with {:ok, name, profile} <- load_profile(profile_dir, to_string(profile_id)),
         :ok <- openhands_only(profile, selected, effort) do
      {mcp, dangling_mcp} = mcp_filter(settings, Model.get(profile, "mcp_server_refs"))

      case profile.name do
        "ACPAgentProfile" ->
          if dangling_mcp != [],
            do: unresolved(mcp: dangling_mcp),
            else: not_ported("ACP agent profiles")

        _ ->
          openhands(
            profile,
            name,
            profile_dir,
            settings,
            cipher,
            mcp,
            dangling_mcp,
            selected,
            effort
          )
      end
    end
  rescue
    e in FileLock.Busy -> busy(e)
  end

  defp defaults do
    {:ok, settings} = Model.validate("PersistedSettings", %Object{})
    settings
  end

  defp selected_ref(nil), do: nil

  defp selected_ref(additions),
    do:
      Model.get(additions, "selected_llm_profile_ref") || Model.get(additions, "llm_profile_ref")

  ## The profile

  defp load_profile(profile_dir, id) do
    dir = AgentStore.dir(profile_dir)
    missing = {:error, {:json, 404, %{detail: "Agent profile with id '#{id}' not found"}}}

    case AgentStore.name_for_id(dir, id) do
      nil ->
        missing

      name ->
        case AgentStore.load(dir, name) do
          {:ok, profile} -> {:ok, name, profile}
          {:error, :not_found} -> missing
          {:error, {:invalid, message}} -> failed("Could not load agent profile: #{message}")
          {:error, other} -> failed("Could not load agent profile: #{inspect(other)}")
        end
    end
  end

  defp openhands_only(%Model{name: "ACPAgentProfile"}, selected, effort) do
    cond do
      selected != nil ->
        launch_error(
          "agent_launch_additions.selected_llm_profile_ref applies only to an OpenHands Agent Profile"
        )

      effort != nil ->
        launch_error(
          "agent_launch_additions.selected_reasoning_effort applies only to an OpenHands Agent Profile"
        )

      true ->
        :ok
    end
  end

  defp openhands_only(_profile, _selected, _effort), do: :ok

  # _compute_mcp_filter: nil passes every server; a list keeps the named
  # ones, in its order, once each.
  defp mcp_filter(settings, refs) do
    servers = settings |> Model.get("agent_settings") |> Model.get("mcp_config")
    servers = servers || %Object{}

    case refs do
      nil ->
        {servers, []}

      refs ->
        refs = Enum.uniq(refs)
        {resolved, dangling} = Enum.split_with(refs, &Object.has_key?(servers, &1))
        {%Object{pairs: Enum.map(resolved, &{&1, Object.get(servers, &1)})}, dangling}
    end
  end

  ## An OpenHands profile

  defp openhands(profile, name, profile_dir, settings, cipher, mcp, dangling_mcp, picked, effort) do
    llm_store = LLMStore.new(profile_dir)
    selected = picked || Model.get(profile, "llm_profile_ref")

    with {:ok, refs} <- llm_refs(profile, name, llm_store, selected),
         {:ok, loaded, dangling_llms} <- load_llms(llm_store, refs, cipher),
         {:ok, meta, meta_llms, dangling_meta, dangling_meta_llms} <-
           load_meta(profile, profile_dir, llm_store, cipher),
         :ok <-
           if(
             dangling_llms != [] or dangling_mcp != [] or dangling_meta != nil or
               dangling_meta_llms != [],
             do:
               unresolved(
                 llms: dangling_llms,
                 mcp: dangling_mcp,
                 meta: dangling_meta,
                 meta_llms: dangling_meta_llms
               ),
             else: :ok
           ),
         {:ok, llm} <- single_route(loaded, effort),
         :ok <- no_marketplaces(settings),
         {:ok, agent_settings} <- build(profile, llm, mcp, meta, meta_llms, settings) do
      launched =
        Model.nested!(
          "LaunchedAgentProfile",
          PyJSON.object(
            agent_profile_id: Model.get(profile, "id"),
            revision: Model.get(profile, "revision"),
            secret_refs: Model.get(profile, "secret_refs"),
            integration_refs: Model.get(profile, "integration_refs"),
            llm_profile_ref: picked
          ),
          %{}
        )

      {:ok,
       %{
         settings: agent_settings,
         raw: PyJSON.object(condenser: raw_condenser(profile_dir, name)),
         launched: launched
       }}
    end
  end

  # _profile_llm_refs.
  defp llm_refs(profile, name, llm_store, selected) do
    case Model.get(profile, "available_llm_profile_refs") do
      nil ->
        {:ok, [selected]}

      "all" ->
        {:ok, Enum.uniq([selected | llm_names(llm_store)])}

      refs ->
        if selected in refs,
          do: {:ok, Enum.uniq([selected | refs])},
          else:
            launch_error(
              "LLM profile #{Validators.py_repr(selected)} is not available to agent profile #{Validators.py_repr(name)}"
            )
    end
  end

  defp llm_names(store) do
    case File.ls(store.dir) do
      {:ok, files} ->
        for f <- files, String.ends_with?(f, ".json"), do: String.replace_suffix(f, ".json", "")

      _ ->
        []
    end
  end

  defp load_llms(store, refs, cipher) do
    Enum.reduce_while(refs, {:ok, [], []}, fn ref, {:ok, loaded, dangling} ->
      case load_llm(store, ref, cipher) do
        {:ok, nil} -> {:cont, {:ok, loaded, dangling ++ [ref]}}
        {:ok, llm} -> {:cont, {:ok, loaded ++ [{ref, llm}], dangling}}
        error -> {:halt, error}
      end
    end)
  end

  # _load_llm: nil when the profile does not exist.
  defp load_llm(store, name, cipher) do
    case LLMStore.load(store, name, cipher) do
      {:ok, llm} ->
        {:ok, llm}

      {:error, :not_found} ->
        {:ok, nil}

      {:error, {:provider_missing, message}} ->
        launch_error("LLM profile #{Validators.py_repr(name)}: #{message}")

      {:error, {:invalid, message}} ->
        failed("Could not load LLM profile #{Validators.py_repr(name)}: #{message}")

      {:error, {:deferred, what}} ->
        not_ported(what)

      {:error, :decryption} ->
        failed("Could not load LLM profile #{Validators.py_repr(name)}: secret decryption failed")

      {:error, other} ->
        failed("Could not load LLM profile #{Validators.py_repr(name)}: #{inspect(other)}")
    end
  rescue
    FileLock.Busy -> failed("LLM profile store is busy", 503)
  end

  defp single_route([{_ref, llm}], effort) do
    llm = Model.put(llm, "stream", launch_stream?(llm))
    llm = if effort != nil, do: Model.put(llm, "reasoning_effort", effort), else: llm
    {:ok, llm}
  end

  defp single_route(_loaded, _effort),
    do: not_ported("an agent profile with several LLM routes (a RouterLLM)")

  # _launch_stream: ordinary routes stream; the credential gate answers
  # complete, non-streaming chat responses only.
  defp launch_stream?(llm),
    do:
      not String.starts_with?(
        Model.get(llm, "provider_connection_id") || "",
        Egress.connection_prefix()
      )

  # _load_meta_profile.
  defp load_meta(profile, profile_dir, llm_store, cipher) do
    name = Model.get(profile, "meta_profile_ref")

    if not Model.get(profile, "enable_classify_and_switch_llm_tool") or name == nil do
      {:ok, nil, %Object{}, nil, []}
    else
      case MetaStore.load(profile_dir, name) do
        {:error, :not_found} ->
          {:ok, nil, %Object{}, name, []}

        {:error, {:invalid, message}} ->
          failed("Could not load meta-profile #{Validators.py_repr(name)}: #{message}")

        {:ok, meta} ->
          refs =
            Enum.uniq([
              Model.get(meta, "classifier_model")
              | Enum.map(Model.get(meta, "classes"), &Model.get(&1, "model"))
            ])

          with {:ok, loaded, dangling} <- load_llms(llm_store, refs, cipher) do
            loaded =
              if Model.get(meta, "prompt_template") != nil,
                do: loaded ++ direct_routes(llm_store, loaded, cipher),
                else: loaded

            {:ok, meta, %Object{pairs: loaded}, nil, dangling}
          end
      end
    end
  end

  # Direct routing may pick any saved LLM profile; one that does not load
  # is skipped.
  defp direct_routes(store, loaded, cipher) do
    for ref <- llm_names(store),
        not List.keymember?(loaded, ref, 0),
        {:ok, %Model{} = llm} <- [load_llm(store, ref, cipher)],
        do: {ref, llm}
  end

  defp no_marketplaces(settings) do
    auto =
      settings
      |> Model.get("marketplaces")
      |> List.wrap()
      |> Enum.any?(fn m ->
        Model.get(m, "trusted") == true and Model.get(m, "token_secret") == nil and
          Model.get(m, "auto_load") == true
      end)

    if auto, do: not_ported("marketplaces a conversation auto-loads"), else: :ok
  end

  ## _build_openhands_settings

  # `discover_profile_skills` (user and public skills) through
  # `_select_skills`: de-duplicated by name (the last wins, in the first's
  # place), the profile's `disabled_skills` denied, its `public_skills` an
  # allow-list over the public tier only.
  defp profile_skills(profile) do
    catalog = SkillLoader.discover_profile_skills()
    denied = MapSet.new(Model.get(profile, "disabled_skills") || [])
    allowed = Model.get(profile, "public_skills")

    public_names =
      if allowed != nil, do: MapSet.new(SkillLoader.discover_public_skill_names())

    by_name =
      Enum.reduce(catalog, [], fn skill, acc ->
        name = Model.get(skill, "name")

        if List.keymember?(acc, name, 0),
          do: List.keyreplace(acc, name, 0, {name, skill}),
          else: acc ++ [{name, skill}]
      end)

    for {name, skill} <- by_name,
        not MapSet.member?(denied, name),
        allowed == nil or name in allowed or
          (public_names != nil and not MapSet.member?(public_names, name)),
        do: skill
  end

  defp build(profile, llm, mcp, meta, meta_llms, settings) do
    context =
      Model.nested!(
        "AgentContext",
        PyJSON.object(
          skills: Enum.map(profile_skills(profile), &Model.dump(&1, :plaintext)),
          system_message_suffix: Model.get(profile, "system_message_suffix"),
          load_project_skills: true,
          disabled_skills: Model.get(profile, "disabled_skills"),
          registered_marketplaces: []
        ),
        %{}
      )

    verification =
      Model.get(profile, "verification")
      |> Model.dump(:plaintext)
      |> Object.put("critic_api_key", critic_api_key(settings))

    payload =
      PyJSON.object(
        schema_version: @schema_version,
        agent_kind: "openhands",
        agent: Model.get(profile, "agent"),
        llm: llm,
        mcp_config: mcp,
        tools: scope_sub_agents(Model.get(profile, "tools")),
        persona: Model.get(profile, "persona"),
        agent_context: context,
        condenser: Model.get(profile, "condenser"),
        verification: verification,
        enable_classify_and_switch_llm_tool:
          Model.get(profile, "enable_classify_and_switch_llm_tool"),
        active_meta_profile: Model.get(profile, "meta_profile_ref"),
        meta_profile: meta,
        meta_profile_llms: meta_llms,
        tool_concurrency_limit: Model.get(profile, "tool_concurrency_limit")
      )

    case Model.validate_agent_settings(payload, %{}) do
      {:ok, settings} ->
        {:ok, settings}

      {:error, {:validation, errors}} ->
        launch_error(
          PyErrors.validation_error(
            "tagged-union[OpenHandsAgentSettings,LLMAgentSettings,ACPAgentSettings]",
            errors
          )
        )

      {:error, other} ->
        launch_error(inspect(other))
    end
  end

  defp critic_api_key(settings) do
    agent_settings = Model.get(settings, "agent_settings")

    case agent_settings.name do
      "ACPAgentSettings" ->
        nil

      _ ->
        case Model.get(agent_settings, "verification") do
          %Model{} = v -> v |> Model.dump(:plaintext) |> Object.get("critic_api_key")
          _ -> nil
        end
    end
  end

  # scope_delegation_tools with SubAgentScope(tools=profile.tools is not None).
  defp scope_sub_agents(nil), do: nil

  defp scope_sub_agents(tools) do
    Enum.map(tools, fn tool ->
      if Migrations.canonical_tool_name(Model.get(tool, "name")) in @delegation do
        params = Model.get(tool, "params")

        Model.put(
          tool,
          "params",
          Object.put(params, "sub_agent_scope", PyJSON.object(tools: true))
        )
      else
        tool
      end
    end)
  end

  # The profile file's condenser as written (nil when unreadable or unset).
  defp raw_condenser(profile_dir, name) do
    path = Path.join(AgentStore.dir(profile_dir), name <> ".json")

    with {:ok, bytes} <- File.read(path),
         {:ok, %Object{} = data} <- PyErrors.json_loads(bytes) do
      Object.get(data, "condenser")
    else
      _ -> nil
    end
  end

  ## Errors

  defp unresolved(parts) do
    llms = Keyword.get(parts, :llms, [])
    mcp = Keyword.get(parts, :mcp, [])
    meta = Keyword.get(parts, :meta)
    meta_llms = Keyword.get(parts, :meta_llms, [])

    problems =
      [
        case llms do
          [] -> nil
          [one] -> "LLM profile #{Validators.py_repr(one)} not found"
          many -> "LLM profile(s) not found: " <> Enum.join(many, ", ")
        end,
        if(mcp != [], do: "MCP server(s) not configured: " <> Enum.join(mcp, ", ")),
        if(meta, do: "Meta-profile #{Validators.py_repr(meta)} not found"),
        if(meta_llms != [],
          do:
            "LLM profile(s) routed to by the meta-profile not found: " <>
              Enum.join(meta_llms, ", ")
        )
      ]
      |> Enum.reject(&is_nil/1)

    detail =
      PyJSON.object(
        code: "unresolved_profile_references",
        message: Enum.join(problems, "; "),
        dangling_llm_profile_ref: List.first(llms),
        dangling_llm_profile_refs: llms,
        dangling_mcp_server_refs: mcp,
        dangling_meta_profile_ref: meta,
        dangling_meta_profile_llm_refs: meta_llms
      )

    {:error, {:json, 422, PyJSON.object(detail: detail)}}
  end

  defp launch_error(message),
    do:
      {:error,
       {:json, 422,
        PyJSON.object(detail: PyJSON.object(code: "invalid_agent_launch", message: message))}}

  defp failed(message, status \\ 500), do: {:error, {:server_error, status, message}}

  defp busy(%FileLock.Busy{} = e) do
    message =
      if String.contains?(to_string(e.path), "agent-profiles"),
        do: "Agent profile store is busy",
        else: "LLM profile store is busy"

    failed(message, 503)
  end

  defp not_ported(what),
    do: {:error, {:json, 501, %{detail: "Not implemented in actor-box yet: #{what}"}}}
end
