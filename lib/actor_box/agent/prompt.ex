defmodule ActorBox.Agent.Prompt do
  @moduledoc """
  The agent's system prompt, as the SDK's section registry assembles it
  (`openhands.sdk.context.prompts`, the `default` preset): the static block
  (`AgentBase.static_system_message`) and the dynamic block
  (`Agent.get_dynamic_context(state)`), which become the
  `SystemPromptEvent`'s `system_prompt` and `dynamic_context`.

  The section texts are the SDK's own, recorded in
  `priv/python/agent_data.json` (`ActorBox.Agent.Data`); the guards and the
  assembly (each rendered text stripped, empty ones dropped, joined with a
  blank line) are ported here.

  Ported: every static section of the default preset (persona, soul with
  `SOUL.md`, memory in both variants, the security policy, the risk tiers
  with `cli_mode`, tool guidance, the model-specific `<IMPORTANT>`), an
  inline `system_prompt`, and the dynamic repository context and available
  skills (`AgentContext._partition_skills`, `_resolve_dynamic_data`), the
  `<PROJECT>` block, custom suffix, secrets (flat and by scope) and date;
  the `project_coordinator` and `project_worker` presets too. What needs the
  parts not ported yet answers `{:error, reason}`: a memory context, the
  planning preset, a custom template or security policy file.
  """

  alias ActorBox.Agent.Data
  alias ActorBox.PyJSON.Object
  alias ActorBox.Skills.Catalog

  @prompt Data.get("prompt")
  @spec_data Data.get("model_prompt_spec")
  @default_filename "system_prompt.j2"
  @default_policy "security_policy.j2"
  @presets Object.get(@prompt, "presets")

  @doc """
  `{:ok, {static, dynamic | nil}}` for an agent (its plaintext dump, an
  `Object`), the tools it resolved (`ActorBox.Agent.Tools` entries) and the
  state's secret registry infos; `opts[:datetime_text]` is the formatted
  `current_datetime` (see `formatted_datetime/2`).
  """
  def build(agent, tools, registry_secrets, opts \\ []) do
    with :ok <- supported(agent) do
      {:ok, {static(agent, tools), dynamic(agent, registry_secrets, opts)}}
    end
  end

  defp supported(agent) do
    context = Object.get(agent, "agent_context")
    filename = Object.get(agent, "system_prompt_filename") || @default_filename
    policy = Object.get(agent, "security_policy_filename")

    cond do
      Object.get(agent, "system_prompt") == nil and preset(filename) == nil ->
        unsupported("a system prompt template other than #{@default_filename}")

      policy not in [nil, "", @default_policy] ->
        unsupported("a custom security policy file")

      match?(%Object{}, context) and present?(Object.get(context, "memory_context")) ->
        unsupported("a memory context")

      true ->
        :ok
    end
  end

  # AgentBase._prompt_preset: the static sections of a built-in prompt
  # filename (the planning preset is not ported).
  defp preset(@default_filename), do: Object.get(@prompt, "static")

  defp preset(filename) do
    by_filename = Object.get(@presets, "by_filename")

    case Object.get(by_filename, filename) do
      name when is_binary(name) -> Object.get(Object.get(@presets, "static"), name)
      _ -> nil
    end
  end

  defp unsupported(what), do: {:error, "Not implemented in actor-box yet: #{what}"}

  defp present?(value), do: is_binary(value) and value != ""

  ## The static block

  defp static(agent, tools) do
    guidance = guidance(tools)

    case Object.get(agent, "system_prompt") do
      text when is_binary(text) ->
        Enum.join([text | guidance], "\n\n")

      nil ->
        kwargs = template_kwargs(agent)
        persona = persona(kwargs)

        (Object.get(agent, "system_prompt_filename") || @default_filename)
        |> preset()
        |> Enum.flat_map(fn entry ->
          name = Object.get(entry, "name")

          if Object.get(entry, "replaced_by_persona") and persona != nil do
            []
          else
            name
            |> render(Object.get(entry, "body"), kwargs, guidance, persona)
            |> insert(Object.get(entry, "insert"))
            |> List.wrap()
          end
        end)
        |> join()
    end
  end

  defp join(texts) do
    texts
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  # project._insert_before_close: the project's lines last inside the block.
  defp insert(nil, _), do: nil
  defp insert(block, nil), do: block

  defp insert(block, [tag, text]) do
    close = "</#{tag}>"

    case :binary.matches(block, close) do
      [] ->
        String.trim_trailing(block) <> "\n" <> text

      matches ->
        {at, len} = List.last(matches)
        head = binary_part(block, 0, at)
        tail = binary_part(block, at + len, byte_size(block) - at - len)
        String.trim_trailing(head) <> "\n" <> text <> "\n" <> close <> tail
    end
  end

  defp render("persona", _body, _kwargs, _guidance, persona), do: persona

  defp render("soul", _body, kwargs, _g, _p) do
    soul = truthy_text(Object.get(kwargs, "soul_content")) || Object.get(@prompt, "default_soul")
    "<SOUL>\n#{soul}\n</SOUL>"
  end

  # The coordinator's <MEMORY> is fixed text.
  defp render("memory", body, _kwargs, _g, _p) when is_binary(body), do: body

  defp render("memory", _body, kwargs, _g, _p) do
    guidance =
      if truthy?(Object.get(kwargs, "memory_enabled")) do
        Object.get(@prompt, "memory_two_tier")
        |> String.replace("{user_memory_line}", user_memory_line())
      else
        Object.get(@prompt, "memory_agents_md")
      end

    "<MEMORY>\n#{guidance}\n</MEMORY>"
  end

  defp render("security", body, kwargs, _g, _p) do
    if truthy?(Object.get(kwargs, "security_policy_filename")), do: body
  end

  defp render("security_risk_assessment", _body, kwargs, _g, _p) do
    if truthy?(Object.get(kwargs, "llm_security_analyzer")) do
      cli = if Object.has_key?(kwargs, "cli_mode"), do: Object.get(kwargs, "cli_mode"), else: true

      if truthy?(cli),
        do: Object.get(@prompt, "risk_cli"),
        else: Object.get(@prompt, "risk_sandbox")
    end
  end

  defp render("tool_guidance", _body, _kwargs, guidance, _p) do
    if guidance != [], do: Enum.join(guidance, "\n\n")
  end

  defp render("model_specific", _body, kwargs, _g, _p) do
    family = Object.get(kwargs, "model_family")

    if is_binary(family) and family != "" do
      variant = Object.get(kwargs, "model_variant")
      by_family = Object.get(@prompt, "important_by_family")
      by_variant = Object.get(@prompt, "important_by_variant")

      body =
        String.trim(
          (Object.get(by_family, family) || "") <>
            ((is_binary(variant) && Object.get(by_variant, variant)) || "")
        )

      if body != "", do: "<IMPORTANT>\n#{body}\n</IMPORTANT>"
    end
  end

  defp render(_name, body, _kwargs, _g, _p), do: body

  # PromptContext.persona: a non-blank string.
  defp persona(kwargs) do
    case Object.get(kwargs, "persona") do
      text when is_binary(text) -> if String.trim(text) != "", do: text
      _ -> nil
    end
  end

  # AgentBase._resolved_template_kwargs (and Agent's persona).
  defp template_kwargs(agent) do
    kwargs = Object.get(agent, "system_prompt_kwargs") || %Object{}
    context = Object.get(agent, "agent_context")
    llm = Object.get(agent, "llm")

    kwargs =
      if Object.has_key?(kwargs, "soul_content"),
        do: kwargs,
        else: Object.put(kwargs, "soul_content", load_soul())

    kwargs =
      Object.put_new(
        kwargs,
        "memory_enabled",
        match?(%Object{}, context) and Object.get(context, "load_memory") == true
      )

    kwargs =
      Object.put(
        kwargs,
        "security_policy_filename",
        Object.get(agent, "security_policy_filename")
      )

    kwargs = Object.put_new(kwargs, "model_name", Object.get(llm, "model"))

    kwargs =
      if Object.has_key?(kwargs, "model_family") and Object.has_key?(kwargs, "model_variant") do
        kwargs
      else
        {family, variant} =
          model_prompt_spec(Object.get(llm, "model"), Object.get(llm, "model_canonical_name"))

        kwargs =
          if family && not Object.has_key?(kwargs, "model_family"),
            do: Object.put(kwargs, "model_family", family),
            else: kwargs

        if variant && not Object.has_key?(kwargs, "model_variant"),
          do: Object.put(kwargs, "model_variant", variant),
          else: kwargs
      end

    case Object.get(agent, "persona") do
      nil -> kwargs
      persona -> Object.put(kwargs, "persona", persona)
    end
  end

  # _load_soul_md: SOUL.md in the user persistence directory, stripped,
  # unless empty or missing.
  defp load_soul do
    case File.read(Path.join(persistence_dir(), "SOUL.md")) do
      {:ok, text} ->
        case String.trim(text) do
          "" -> Object.get(@prompt, "default_soul")
          content -> content
        end

      _ ->
        Object.get(@prompt, "default_soul")
    end
  end

  defp persistence_dir do
    case System.get_env("OH_PERSISTENCE_DIR") do
      dir when dir not in [nil, ""] -> Path.expand(dir)
      _ -> Path.expand("~/.openhands")
    end
  end

  # MemorySection._user_memory_line: the literal `~/.openhands/memory/`
  # unless OH_PERSISTENCE_DIR names another base.
  defp user_memory_line do
    location =
      case System.get_env("OH_PERSISTENCE_DIR") do
        dir when dir not in [nil, ""] -> Path.join(Path.expand(dir), "memory")
        _ -> "~/.openhands/memory"
      end

    "* User memory: `#{location}/` — knowledge and preferences that apply across all projects."
  end

  @doc "`get_model_prompt_spec(model, canonical)`: `{family, variant}`."
  def model_prompt_spec(model, canonical) do
    family = match_family(model) || (canonical && match_family(canonical))
    variant = family && match_variant(family, model, canonical)
    {family, variant}
  end

  defp normalize(nil), do: ""
  defp normalize(name), do: name |> String.trim() |> String.downcase()

  defp match_family(name) do
    normalized = normalize(name)

    if normalized != "" do
      Object.get(@spec_data, "families").pairs
      |> Enum.find_value(fn {family, patterns} ->
        if Enum.any?(patterns, &String.contains?(normalized, &1)), do: family
      end)
    end
  end

  defp match_variant(family, model, canonical) do
    patterns = Object.get(Object.get(@spec_data, "variants"), family)
    candidate = if normalize(canonical) != "", do: normalize(canonical), else: normalize(model)

    if patterns && candidate != "" do
      Enum.find_value(patterns, fn [variant, subs] ->
        if Enum.any?(subs, &String.contains?(candidate, &1)), do: variant
      end)
    end
  end

  defp guidance(tools) do
    tools
    |> Enum.map(& &1.prompt_guidance)
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
  end

  ## The dynamic block

  defp dynamic(agent, registry_secrets, opts) do
    context = Object.get(agent, "agent_context")

    context =
      cond do
        match?(%Object{}, context) -> context
        registry_secrets != [] -> :default
        true -> nil
      end

    case context do
      nil ->
        nil

      context ->
        {now, suffix, context_secrets, skills} =
          case context do
            :default ->
              {opts[:default_datetime_text], nil, [], []}

            context ->
              {opts[:datetime_text], Object.get(context, "system_message_suffix"),
               context_secret_infos(context), Object.get(context, "skills") || []}
          end

        secrets = merge_secrets(context_secrets, registry_secrets)
        {repo, available} = partition_skills(skills)
        repo = gate_repo_skills(repo, Object.get(agent, "llm"))

        texts =
          [
            if(repo != [], do: repo_context(repo)),
            project_context(context),
            if(available != [], do: available_skills(Catalog.to_prompt(available))),
            if(is_binary(suffix) and String.trim(suffix) != "", do: suffix),
            if(secrets != [], do: secrets_section(secrets)),
            if(now,
              do: "<CURRENT_DATETIME>\nThe current date and time is: #{now}\n</CURRENT_DATETIME>"
            )
          ]
          |> Enum.reject(&is_nil/1)

        case join(texts) do
          "" -> nil
          text -> text
        end
    end
  end

  @doc """
  `AgentContext._partition_skills` over skill dumps: `{repo, available}`.
  AgentSkills-format and triggered skills are listed unless direct model
  invocation is disabled; the rest (legacy, no trigger) are repository context.
  """
  def partition_skills(skills) do
    Enum.reduce(skills, {[], []}, fn s, {repo, available} ->
      cond do
        Object.get(s, "is_agentskills_format") == true or Object.get(s, "trigger") != nil ->
          if Object.get(s, "disable_model_invocation") == true,
            do: {repo, available},
            else: {repo, available ++ [s]}

        true ->
          {repo ++ [s], available}
      end
    end)
  end

  # Vendor-specific repo skills (`claude`, `gemini`) only for their family.
  defp gate_repo_skills(repo, llm) do
    model = (match?(%Object{}, llm) && Object.get(llm, "model")) || nil
    canonical = (match?(%Object{}, llm) && Object.get(llm, "model_canonical_name")) || nil

    if present?(model) or present?(canonical) do
      {family, _} = model_prompt_spec(model || "", canonical)
      family = String.downcase(family || "")

      if family == "" do
        repo
      else
        Enum.reject(repo, fn s ->
          case String.downcase(Object.get(s, "name") || "") do
            "claude" ->
              not (String.contains?(family, "anthropic") or String.contains?(family, "claude"))

            "gemini" ->
              not (String.contains?(family, "gemini") or String.contains?(family, "google_gemini"))

            _ ->
              false
          end
        end)
      end
    else
      repo
    end
  end

  # ProjectContextSection.
  defp project_context(%Object{} = context) do
    case Object.get(context, "project_context") do
      text when is_binary(text) ->
        if String.trim(text) != "", do: "<PROJECT>\n#{String.trim(text)}\n</PROJECT>"

      _ ->
        nil
    end
  end

  defp project_context(_), do: nil

  defp repo_context(repo) do
    blocks =
      Enum.map_join(repo, fn s ->
        "\n[BEGIN context from [#{Object.get(s, "name")}]]\n#{Object.get(s, "content")}\n[END Context]\n"
      end)

    Object.get(@prompt, "repo_context_head") <> blocks <> Object.get(@prompt, "repo_context_tail")
  end

  defp available_skills(text) do
    Object.get(@prompt, "available_skills_head") <>
      text <> Object.get(@prompt, "available_skills_tail")
  end

  @mark "@@ACTOR_BOX@@"

  @doc """
  `skill_knowledge_info.j2` for triggered skills, `{trigger, content,
  location}` each: one `<EXTRA_INFO>` block per skill, blank-line separated.
  """
  def skill_knowledge(triggered) do
    knowledge = Object.get(@prompt, "skill_knowledge")

    Enum.map_join(triggered, "\n\n", fn {trigger, content, location} ->
      template =
        if location not in [nil, ""],
          do: Object.get(knowledge, "with_location"),
          else: Object.get(knowledge, "without_location")

      template
      |> String.replace(@mark <> "T1", trigger)
      |> String.replace(@mark <> "L1", location || "")
      |> String.replace(@mark <> "C1", content)
    end)
  end

  # AgentContext.get_secret_infos: plain strings carry no description.
  defp context_secret_infos(context) do
    case Object.get(context, "secrets") do
      %Object{pairs: pairs} ->
        Enum.map(pairs, fn {name, value} ->
          case value do
            %Object{} = source ->
              %{
                name: name,
                description: Object.get(source, "description"),
                scope: Object.get(source, "scope"),
                scope_description: Object.get(source, "scope_description")
              }

            _ ->
              %{name: name, description: nil, scope: nil, scope_description: nil}
          end
        end)

      _ ->
        []
    end
  end

  # Registry infos override the context's by name, keeping first positions.
  defp merge_secrets(base, []), do: base

  defp merge_secrets(base, additional) do
    Enum.reduce(additional, base, fn info, acc ->
      case Enum.find_index(acc, &(&1.name == info.name)) do
        nil -> acc ++ [info]
        i -> List.replace_at(acc, i, info)
      end
    end)
  end

  @doc "Secret infos of a dumped `SecretRegistry` (`get_secret_infos`)."
  def registry_secret_infos(%Object{} = registry) do
    case Object.get(registry, "secret_sources") do
      %Object{pairs: pairs} ->
        Enum.map(pairs, fn {name, source} ->
          %{
            name: name,
            description: Object.get(source, "description"),
            scope: Object.get(source, "scope"),
            scope_description: Object.get(source, "scope_description")
          }
        end)

      _ ->
        []
    end
  end

  def registry_secret_infos(_), do: []

  defp secrets_section(infos) do
    Object.get(@prompt, "secrets_head") <>
      Enum.join(secret_lines(infos)) <> Object.get(@prompt, "secrets_tail")
  end

  defp secret_line(info) do
    desc = if info.description not in [nil, ""], do: " - #{info.description}", else: ""
    "\n* **$#{info.name}**#{desc}\n"
  end

  defp secret_lines(infos) do
    if Enum.any?(infos, &(&1.scope not in [nil, ""])) do
      groups =
        Enum.reduce(infos, [], fn info, acc ->
          scope = if info.scope in [nil, ""], do: nil, else: info.scope

          case List.keyfind(acc, scope, 0) do
            nil ->
              acc ++ [{scope, info.scope_description, [info]}]

            {^scope, desc, members} ->
              desc = if desc in [nil, ""], do: info.scope_description, else: desc
              List.keyreplace(acc, scope, 0, {scope, desc, members ++ [info]})
          end
        end)

      {unscoped, scoped} = Enum.split_with(groups, fn {scope, _, _} -> scope == nil end)

      Enum.flat_map(scoped ++ unscoped, fn {scope, desc, members} ->
        head =
          if scope != nil,
            do: ["\n### #{scope}\n"] ++ if(desc not in [nil, ""], do: ["#{desc}\n"], else: []),
            else: []

        head ++ Enum.map(members, &secret_line/1)
      end)
    else
      Enum.map(infos, &secret_line/1)
    end
  end

  @doc """
  The `<CURRENT_DATETIME>` text of an agent context's `current_datetime`
  (`get_formatted_datetime`): a datetime is cut to the minute of its own
  wall clock; a string is used as it is. A conversation started in this
  process holds a datetime (`launched: true`); one loaded from
  `base_state.json` holds the string pydantic kept.
  """
  def formatted_datetime(value, launched) do
    cond do
      not is_binary(value) ->
        nil

      launched ->
        case Regex.run(~r/\A(\d{4}-\d{2}-\d{2}T\d{2}:\d{2})/, value) do
          [_, minute] -> minute
          _ -> value
        end

      true ->
        value
    end
  end

  @doc "A default `AgentContext()`'s date (local time, to the minute)."
  def now_minute do
    {{y, mo, d}, {h, mi, _}} = :calendar.local_time()

    :io_lib.format("~4..0B-~2..0B-~2..0BT~2..0B:~2..0B", [y, mo, d, h, mi])
    |> IO.iodata_to_binary()
  end

  defp truthy?(value), do: value not in [nil, false, "", 0, [], %Object{pairs: []}]
  defp truthy_text(value), do: if(truthy?(value), do: to_string(value))
end
