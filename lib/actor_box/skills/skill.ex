defmodule ActorBox.Skills.Skill do
  @moduledoc """
  One skill file as the SDK reads it (`openhands/sdk/skills/skill.py`):
  `Skill.load` (`_load_agentskills_skill` for `SKILL.md`,
  `_load_legacy_openhands_skill` and `_handle_third_party` for the rest),
  `_create_skill_from_metadata`, `_handle_nested_third_party`, and the
  model's methods `match_trigger` (`_keyword_matches`), `match_path_trigger`
  (`path_matches_glob`), `get_skill_type`, `get_triggers`,
  `requires_user_input`. From `skills/utils.py`: `validate_skill_name`,
  `discover_skill_resources`, `find_mcp_config`, `load_mcp_config` (with
  `expand_mcp_variables`).

  A skill is the `%Model{name: "Skill"}` of `ActorBox.Settings.Model`, so it
  validates and dumps (`model_dump(mode="json")`) as the SDK's `Skill`; its
  validators (`_parse_allowed_tools`, `_convert_metadata_values`,
  `_validate_mcp_tools`, `_truncate_long_description`,
  `_append_missing_variables_prompt`, `_path_rules_are_trigger_only`) are
  `before_field/2` and `after_model/1` here, called from
  `ActorBox.Settings.Validators`.

  Loading answers `{:ok, skill}` or `{:error, message}`, where Python
  raises (a `SkillValidationError`, a pydantic `ValidationError`, a YAML or
  `OSError`): the callers log and skip such a file. `.mcp.json` is not
  validated by FastMCP's `MCPConfig` here, only as `MCPServer`s.
  """

  require Logger

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.{Model, Validators}
  alias ActorBox.Skills.{Frontmatter, Paths, YAML}

  @third_party %{
    ".cursorrules" => "cursorrules",
    "agents.md" => "agents",
    "agent.md" => "agents",
    "claude.md" => "claude",
    "gemini.md" => "gemini"
  }

  @max_description 1024
  @truncate_notice "<response clipped><NOTE>Due to the max output limit, only part of the full description is shown. Call invoke_skill(name=\"{name}\") to load the full skill.</NOTE>"
  @missing_variables "\n\nIf the user didn't provide any of these variables, ask the user to provide them first before the agent can proceed with the task."
  @name_pattern ~r/^[a-z0-9]+(-[a-z0-9]+)*$/

  @doc "`Skill.PATH_TO_THIRD_PARTY_SKILL_NAME`: lowercased file name to skill name."
  def third_party_names, do: @third_party

  @doc """
  `Skill.load(path, skill_base_dir, strict, skip_mcp)`. Options:
  `:skill_base_dir`, `:strict` (default true), `:skip_mcp` (default false).
  """
  def load(path, opts \\ []) do
    with {:ok, text} <- read_text(path) do
      if String.downcase(Path.basename(path)) == "skill.md",
        do:
          load_agentskills(
            path,
            text,
            Keyword.get(opts, :strict, true),
            Keyword.get(opts, :skip_mcp, false)
          ),
        else: load_legacy(path, text, Keyword.get(opts, :skill_base_dir))
    end
  end

  @doc """
  `open(path, encoding="utf-8").read()`: the text with universal newlines,
  or `{:error, message}` (an `OSError` or `UnicodeDecodeError`).
  """
  def read_text(path) do
    case File.read(path) do
      {:ok, bytes} ->
        if String.valid?(bytes),
          do: {:ok, bytes |> String.replace("\r\n", "\n") |> String.replace("\r", "\n")},
          else: {:error, "'utf-8' codec can't decode the file #{path}"}

      {:error, reason} ->
        {:error,
         "[Errno #{errno(reason)}] #{:file.format_error(reason)}: #{Validators.py_repr(path)}"}
    end
  end

  defp errno(:enoent), do: 2
  defp errno(:eacces), do: 13
  defp errno(:eisdir), do: 21
  defp errno(_), do: 5

  defp load_agentskills(path, text, strict, skip_mcp) do
    skill_root = Path.dirname(path)
    directory_name = Path.basename(skill_root)

    with {:ok, meta, content} <- Frontmatter.load(text),
         agent_name = YAML.py_str(Object.get(meta, "name", directory_name)),
         :ok <- check_name(strict, agent_name, directory_name),
         {:ok, mcp_tools} <- skill_mcp(skill_root, skip_mcp) do
      resources = discover_resources(skill_root)
      resources = if resources_empty?(resources), do: nil, else: resources
      from_metadata(agent_name, content, path, meta, mcp_tools, resources, true)
    end
  end

  defp check_name(false, _name, _dir), do: :ok

  defp check_name(true, name, dir) do
    case validate_skill_name(name, dir) do
      [] -> :ok
      errors -> {:error, "Invalid skill name '#{name}': #{Enum.join(errors, "; ")}"}
    end
  end

  @doc "`validate_skill_name(name, directory_name)`: the AgentSkills naming errors."
  def validate_skill_name(name, directory_name \\ nil) do
    if name == "" do
      ["Name cannot be empty"]
    else
      length = name |> String.codepoints() |> length()

      [
        if(length > 64, do: "Name exceeds 64 characters: #{length}"),
        if(not Regex.match?(@name_pattern, name),
          do:
            "Name must be lowercase alphanumeric with single hyphens (e.g., 'my-skill', 'pdf-tools')"
        ),
        if(directory_name not in [nil, ""] and name != directory_name,
          do: "Name '#{name}' does not match directory '#{directory_name}'"
        )
      ]
      |> Enum.reject(&is_nil/1)
    end
  end

  defp load_legacy(path, text, base) do
    case third_party(path, text) do
      {:ok, _} = skill ->
        skill

      nil ->
        derived =
          if base != nil,
            do: path |> Paths.relative_to(base) |> Paths.without_suffix(),
            else: Paths.stem(path)

        with {:ok, meta, content} <- Frontmatter.load(text) do
          agent_name = YAML.py_str(Object.get(meta, "name", derived))

          case Object.get(meta, "mcp_tools") do
            nil -> from_metadata(agent_name, content, path, meta, nil)
            %Object{} = mcp -> from_metadata(agent_name, content, path, meta, mcp)
            _ -> {:error, "mcp_tools must be a dictionary or None"}
          end
        end
    end
  end

  # Skill._handle_third_party: AGENTS.md, .cursorrules and the like are
  # always-active skills of their whole text, frontmatter included.
  defp third_party(path, text) do
    case Map.fetch(@third_party, String.downcase(Path.basename(path))) do
      {:ok, name} -> build(name: name, content: text, source: path, trigger: nil)
      :error -> nil
    end
  end

  @doc """
  `Skill._handle_nested_third_party(path, content, rel_dir)`: a nested
  AGENTS.md (or other third-party file) as a path rule scoped to `rel_dir`.
  """
  def nested_third_party(path, content, rel_dir) do
    case Map.fetch(@third_party, String.downcase(Path.basename(path))) do
      {:ok, name} ->
        build(
          name: "#{name}:#{rel_dir}",
          content: content,
          source: path,
          trigger: PyJSON.object(type: "path", paths: ["#{rel_dir}/**"])
        )

      :error ->
        nil
    end
  end

  # Skill._create_skill_from_metadata.
  defp from_metadata(name, content, path, meta, mcp_tools, resources \\ nil, agentskills \\ false) do
    allowed = Object.get(meta, "allowed-tools", Object.get(meta, "allowed_tools"))

    disable =
      Object.get(meta, "disable-model-invocation", Object.get(meta, "disable_model_invocation"))

    fields =
      [
        description: Object.get(meta, "description"),
        license: Object.get(meta, "license"),
        compatibility: Object.get(meta, "compatibility"),
        metadata: Object.get(meta, "metadata"),
        allowed_tools: allowed,
        disable_model_invocation: disable
      ]
      |> Enum.reject(fn {_, v} -> v == nil end)

    keywords = Object.get(meta, "triggers", [])

    with true <- is_list(keywords) || {:error, "Triggers must be a list of strings"},
         {:ok, paths} <- parse_paths(Object.get(meta, "paths")) do
      base = [
        name: name,
        content: content,
        source: path,
        mcp_tools: mcp_tools,
        resources: resources,
        is_agentskills_format: agentskills
      ]

      cond do
        paths != nil ->
          ignored =
            if(keywords != [], do: ["'triggers': #{YAML.py_repr(keywords)}"], else: []) ++
              if Object.has_key?(meta, "inputs"), do: ["'inputs'"], else: []

          if ignored != [] do
            joined = Enum.join(ignored, " and ")

            Logger.warning(
              "Skill '#{name}' declares 'paths:' together with #{joined}; 'paths:' takes precedence (path-triggered rule) and #{joined} will be ignored. A skill can be either path-triggered OR model-invocable, not both."
            )
          end

          build(base ++ [trigger: PyJSON.object(type: "path", paths: paths)] ++ fields)

        Object.has_key?(meta, "inputs") ->
          keyword = "/" <> name
          keywords = if keyword in keywords, do: keywords, else: keywords ++ [keyword]

          case Object.get(meta, "inputs") do
            inputs when is_list(inputs) ->
              build(
                base ++
                  [trigger: PyJSON.object(type: "task", triggers: keywords), inputs: inputs] ++
                  fields
              )

            _ ->
              {:error, "inputs must be a list"}
          end

        keywords != [] ->
          build(base ++ [trigger: PyJSON.object(type: "keyword", keywords: keywords)] ++ fields)

        true ->
          build(base ++ [trigger: nil] ++ fields)
      end
    end
  end

  defp parse_paths(nil), do: {:ok, nil}

  defp parse_paths(value) when is_binary(value), do: parse_paths(String.split(value, ","))

  defp parse_paths(list) when is_list(list) do
    case list
         |> Enum.map(&(&1 |> YAML.py_str() |> Frontmatter.py_strip()))
         |> Enum.reject(&(&1 == "")) do
      [] -> {:ok, nil}
      paths -> {:ok, paths}
    end
  end

  defp parse_paths(_), do: {:error, "paths must be a string or list"}

  @doc "`Skill(**fields)`: validate the fields as the SDK's `Skill` model."
  def build(fields) do
    case Model.validate("Skill", PyJSON.object(fields)) do
      {:ok, skill} -> {:ok, skill}
      {:error, {:skill_validation, message}} -> {:error, message}
      {:error, {:validation, errors}} -> {:error, validation_message(errors)}
      {:error, other} -> {:error, inspect(other)}
    end
  end

  defp validation_message(errors) when is_list(errors) do
    n = length(errors)

    "#{n} validation error#{if n == 1, do: "", else: "s"} for Skill\n" <>
      Enum.map_join(errors, "\n", fn e ->
        loc = e |> Map.get(:loc, []) |> Enum.map_join(".", &to_string/1)
        "#{loc}\n  #{Map.get(e, :msg)}"
      end)
  end

  defp validation_message(other), do: inspect(other)

  ## Model validators

  @doc false
  # Skill._parse_allowed_tools, _convert_metadata_values, _validate_mcp_tools.
  def before_field("allowed_tools", nil), do: {:ok, nil}
  def before_field("allowed_tools", value) when is_binary(value), do: {:ok, py_split(value)}

  def before_field("allowed_tools", list) when is_list(list),
    do: {:ok, Enum.map(list, &YAML.py_str/1)}

  def before_field("allowed_tools", _), do: abort("allowed-tools must be a string or list")

  def before_field("metadata", nil), do: {:ok, nil}

  def before_field("metadata", %Object{pairs: pairs}),
    do: {:ok, %Object{pairs: Enum.map(pairs, fn {k, v} -> {YAML.py_str(k), YAML.py_str(v)} end)}}

  def before_field("metadata", _), do: abort("metadata must be a dictionary")

  def before_field("mcp_tools", nil), do: {:ok, nil}

  def before_field("mcp_tools", %Object{} = value) do
    servers = coerce_mcp_config(value)

    Enum.each(servers.pairs, fn {name, server} ->
      if not is_binary(name), do: abort("Invalid MCP config dictionary: keys must be strings")

      case Model.validate("MCPServer", server) do
        {:ok, _} -> :ok
        {:error, reason} -> abort("Invalid MCP config dictionary: #{inspect(reason)}")
      end
    end)

    {:ok, servers}
  end

  def before_field("mcp_tools", _), do: abort("mcp_tools must be a dictionary or None")

  defp abort(message), do: throw({:abort, {:skill_validation, message}})

  @doc false
  # Skill._truncate_long_description, _append_missing_variables_prompt,
  # _path_rules_are_trigger_only, in that order.
  def after_model(skill) do
    skill = skill |> truncate_description() |> append_missing_variables()

    skill =
      if trigger_type(skill) == "path",
        do: Model.put(skill, "disable_model_invocation", true),
        else: skill

    {:ok, skill}
  end

  defp truncate_description(skill) do
    description = Model.get(skill, "description")
    name = Model.get(skill, "name")

    if is_binary(description) and cp_length(description) > @max_description do
      Logger.warning(
        "Skill '#{name}' description truncated from #{cp_length(description)} to #{@max_description} characters"
      )

      notice = String.replace(@truncate_notice, "{name}", name)

      Model.put(
        skill,
        "description",
        ActorBox.Tools.FileEditor.truncate(description, @max_description, notice)
      )
    else
      skill
    end
  end

  defp append_missing_variables(skill) do
    content = Model.get(skill, "content")

    if trigger_type(skill) == "task" and
         (requires_user_input?(skill) or Model.get(skill, "inputs") != []) and
         content != "" and not String.contains?(content, @missing_variables),
       do: Model.put(skill, "content", content <> @missing_variables),
       else: skill
  end

  @doc "`Skill.requires_user_input()`: the content holds a `${variable}`."
  def requires_user_input?(skill),
    do: Regex.match?(~r/\$\{[a-zA-Z_][a-zA-Z0-9_]*\}/, Model.get(skill, "content"))

  defp cp_length(text), do: ActorBox.Tools.FileEditor.cp_length(text)

  # Python's str.split(): runs of Unicode whitespace.
  defp py_split(text) do
    String.split(
      text,
      ~r/[\t\n\x{0b}\f\r \x{1c}-\x{1f}\x{85}\x{a0}\x{1680}\x{2000}-\x{200a}\x{2028}\x{2029}\x{202f}\x{205f}\x{3000}]+/u,
      trim: true
    )
  end

  ## MCP

  @doc """
  `coerce_mcp_config(value)` before validation: an `mcpServers` wrapper
  unwrapped, `type` read as `transport` (`shttp` is `http`), unknown server
  fields dropped.
  """
  def coerce_mcp_config(%Object{} = value) do
    value =
      cond do
        value.pairs == [] -> %Object{}
        Object.has_key?(value, "mcpServers") -> Object.get(value, "mcpServers") || %Object{}
        true -> value
      end

    known = Model.meta("MCPServer").fields

    case value do
      %Object{pairs: pairs} ->
        %Object{
          pairs:
            Enum.map(pairs, fn
              {name, %Object{} = server} -> {name, drop_unknown(server, known)}
              other -> other
            end)
        }

      other ->
        abort("Invalid MCP config dictionary: #{inspect(other)}")
    end
  end

  defp drop_unknown(server, known) do
    {typed, server} = Object.pop(server, "type")

    server =
      cond do
        not Object.has_key?(server, "transport") and typed != nil ->
          Object.put(server, "transport", shttp(typed))

        Object.has_key?(server, "transport") ->
          Object.put(server, "transport", shttp(Object.get(server, "transport")))

        true ->
          server
      end

    %Object{pairs: Enum.filter(server.pairs, fn {k, _} -> k in known end)}
  end

  defp shttp("shttp"), do: "http"
  defp shttp(other), do: other

  defp skill_mcp(_root, true), do: {:ok, nil}

  defp skill_mcp(root, false) do
    path = Path.join(root, ".mcp.json")

    if File.regular?(path) do
      with {:ok, config} <- load_mcp_config(path, root) do
        {:ok, coerce_mcp_config(Object.get(config, "mcpServers", %Object{}) || %Object{})}
      end
    else
      {:ok, nil}
    end
  end

  @doc """
  `load_mcp_config(path, skill_root)`: the JSON object with `${VAR}` and
  `${VAR:-default}` expanded from `SKILL_ROOT` and the environment.
  """
  def load_mcp_config(path, skill_root) do
    with {:ok, bytes} <- File.read(path) |> file_error(path),
         {:ok, config} <- decode_mcp(bytes, path) do
      case config do
        %Object{} ->
          {:ok, expand(config, %{"SKILL_ROOT" => skill_root})}

        other ->
          {:error, "Invalid .mcp.json format: expected object, got #{Validators.py_type(other)}"}
      end
    end
  end

  defp file_error({:ok, _} = ok, _path), do: ok

  defp file_error({:error, reason}, path),
    do: {:error, "Cannot read #{path}: #{:file.format_error(reason)}"}

  defp decode_mcp(bytes, path) do
    case PyJSON.decode(bytes) do
      {:ok, config} -> {:ok, config}
      {:error, %{} = error} -> {:error, "Invalid JSON in #{path}: #{Exception.message(error)}"}
      {:error, _} -> {:error, "Cannot read #{path}: invalid UTF-8"}
    end
  end

  @var ~r/\$\{([a-zA-Z_][a-zA-Z0-9_]*)(?::-([^}]*))?\}/

  defp expand(value, vars) when is_binary(value) do
    Regex.replace(@var, value, fn whole, name, default ->
      cond do
        Map.has_key?(vars, name) -> vars[name]
        System.get_env(name) != nil -> System.get_env(name)
        String.contains?(whole, ":-") -> default
        true -> whole
      end
    end)
  end

  defp expand(%Object{pairs: pairs}, vars),
    do: %Object{pairs: Enum.map(pairs, fn {k, v} -> {expand(k, vars), expand(v, vars)} end)}

  defp expand(list, vars) when is_list(list), do: Enum.map(list, &expand(&1, vars))
  defp expand(other, _vars), do: other

  ## Resources

  @doc """
  `discover_skill_resources(skill_dir)`: the files under `scripts/`,
  `references/` and `assets/` (relative, sorted), with the resolved root.
  """
  def discover_resources(skill_root) do
    lists =
      for kind <- ~w(scripts references assets) do
        dir = Path.join(skill_root, kind)
        {kind, if(File.dir?(dir), do: dir |> Paths.rglob_files() |> Enum.sort(), else: [])}
      end

    PyJSON.object([{"skill_root", Paths.resolve(skill_root)} | lists])
  end

  defp resources_empty?(resources),
    do: Enum.all?(~w(scripts references assets), &(Object.get(resources, &1) == []))

  ## Methods

  @doc "The skill's trigger type: `\"keyword\"`, `\"task\"`, `\"path\"` or `nil`."
  def trigger_type(skill) do
    case Model.get(skill, "trigger") do
      nil -> nil
      %Model{name: "KeywordTrigger"} -> "keyword"
      %Model{name: "TaskTrigger"} -> "task"
      %Model{name: "PathTrigger"} -> "path"
    end
  end

  @doc "`Skill.get_skill_type()`: `agentskills`, `repo` (no trigger) or `knowledge`."
  def skill_type(skill) do
    cond do
      Model.get(skill, "is_agentskills_format") -> "agentskills"
      Model.get(skill, "trigger") == nil -> "repo"
      true -> "knowledge"
    end
  end

  @doc "`Skill.get_triggers()`: the keywords of a keyword or task trigger."
  def triggers(skill) do
    case Model.get(skill, "trigger") do
      %Model{name: "KeywordTrigger"} = t -> Model.get(t, "keywords")
      %Model{name: "TaskTrigger"} = t -> Model.get(t, "triggers")
      _ -> []
    end
  end

  @doc """
  `Skill.match_trigger(message)`: the first keyword found in the message as
  a whole token (between non-alphanumerics), case-insensitively, or `nil`.
  """
  def match_trigger(skill, message) do
    lower = String.downcase(message)
    Enum.find(triggers(skill), &keyword_matches?(&1, lower))
  end

  defp keyword_matches?(keyword, message_lower) do
    keyword = String.downcase(keyword)

    keyword != "" and
      Regex.match?(~r/(?<![a-z0-9])#{Regex.escape(keyword)}(?![a-z0-9])/u, message_lower)
  end

  @doc "`Skill.match_path_trigger(file_path)`: the first path glob matching, or `nil`."
  def match_path_trigger(skill, file_path) do
    case Model.get(skill, "trigger") do
      %Model{name: "PathTrigger"} = t ->
        Enum.find(Model.get(t, "paths"), &path_matches_glob?(file_path, &1))

      _ ->
        nil
    end
  end

  @doc """
  `path_matches_glob(file_path, pattern)`: gitignore-style (`**` across
  directories, `*` and `?` within one; a pattern without `/` matches the
  basename at any depth), case-sensitive.
  """
  def path_matches_glob?(_file_path, ""), do: false

  def path_matches_glob?(file_path, pattern) do
    pattern = if String.contains?(pattern, "/"), do: pattern, else: "**/" <> pattern

    body =
      Regex.scan(~r/\*\*\/|\*\*|\*|\?|[^*?]+/su, pattern)
      |> Enum.map_join(fn
        ["**/"] -> "(?:.*/)?"
        ["**"] -> ".*"
        ["*"] -> "[^/]*"
        ["?"] -> "[^/]"
        [text] -> Regex.escape(text)
      end)

    Regex.match?(Regex.compile!("\\A(?s:#{body})\\z", "u"), file_path)
  end
end
