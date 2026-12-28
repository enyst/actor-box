defmodule ActorBox.Plugins.Plugin do
  @moduledoc """
  The SDK's `Plugin.load(path)` (`openhands.sdk.plugin`): a plugin folder
  read in one of its two formats (`openhands.sdk.plugin.format`), the
  Agent Plugins format (a root `plugin.json` that names its `$schema`) or
  else the Claude Code one (`.plugin/plugin.json` or
  `.claude-plugin/plugin.json`, or a manifest inferred from the folder's
  name).

  A plugin here is a map: `name`, `version`, `description` (its manifest's),
  `path` (the resolved folder), `format`, `skills` (the `skills/` folder's,
  or a root `SKILL.md`, sorted by source) and `commands` (the `commands/`
  folder's, under `dev.openhands/` in the Agent Plugins format). The
  manifest is checked as the SDK checks it, and a manifest error is the
  only error that fails a load besides a missing folder; every other part
  isolates its own failures.

  An Agent Plugins `mcp.json` is read for the one effect a load has on
  disk: a usable stdio server's `PLUGIN_DATA` folder is created
  (`ActorBox.Plugins.AgentMCP`). Hooks, agents and the Claude Code
  `.mcp.json` are not read yet: no route answers with them, and they leave
  nothing on disk.
  """

  require Logger

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model
  alias ActorBox.Skills.{Frontmatter, Loader, Paths, Skill, YAML}

  @manifest_dirs [".plugin", ".claude-plugin"]
  @namespace "dev.openhands"
  @schema_url "https://agent-plugins.org/schemas/1.0.0/plugin.schema.json"
  @schema_fields ~w($schema name version description author homepage repository license keywords extensions)
  @name_pattern ~r/^(?!.*(?:--|\.\.))[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?$/
  @files_limit 2000

  @doc "`Plugin.load(path)`: `{:ok, plugin}` or `{:error, message}` (FileNotFoundError, ValueError)."
  def load(path) do
    dir = Paths.resolve(path)

    if File.dir?(dir) do
      format = detect(dir)

      with {:ok, manifest} <- load_manifest(format, dir) do
        skills = load_skills(dir)
        if format == :agent_plugins, do: ActorBox.Plugins.AgentMCP.load(dir)
        commands = load_commands(format, dir)

        {:ok,
         %{
           name: manifest.name,
           version: manifest.version,
           description: manifest.description,
           entry_command: manifest.entry_command,
           path: Paths.py(dir),
           format: format,
           skills: skills,
           commands: commands
         }}
      end
    else
      {:error, "Plugin directory not found: #{dir}"}
    end
  end

  @doc """
  `plugin.get_all_skills()`, as `PluginSkillSummary` pairs: the skills,
  then each command as `<plugin>:<command>`.
  """
  def skill_summaries(plugin) do
    skills =
      for skill <- plugin.skills,
          do: {Model.get(skill, "name"), Model.get(skill, "description")}

    commands =
      for command <- plugin.commands do
        description =
          if command.description == "",
            do: "Command #{command.name} from #{plugin.name}",
            else: command.description

        {"#{plugin.name}:#{command.name}", description}
      end

    for {name, description} <- skills ++ commands,
        do: PyJSON.object(name: name, description: description)
  end

  @doc """
  `_list_plugin_files(root)`: the folder's files as sorted, root-relative
  POSIX paths (`os.walk`: `.git` folders pruned, symlinked folders not
  descended into), at most #{@files_limit}.
  """
  def files(root) do
    root
    |> walk("")
    |> Enum.sort()
    |> Enum.take(@files_limit)
  end

  defp walk(dir, rel) do
    case File.ls(dir) do
      {:ok, names} ->
        Enum.flat_map(names, fn name ->
          path = Path.join(dir, name)
          rel_path = if rel == "", do: name, else: rel <> "/" <> name

          cond do
            not File.dir?(path) -> [rel_path]
            name == ".git" -> []
            match?({:ok, %{type: :symlink}}, File.lstat(path)) -> []
            true -> walk(path, rel_path)
          end
        end)

      {:error, _} ->
        []
    end
  end

  ## Formats

  # detect_format: Agent Plugins when a root plugin.json is unreadable, not
  # an object, or names a $schema; Claude Code otherwise.
  defp detect(dir) do
    manifest = Path.join(dir, "plugin.json")

    cond do
      not File.regular?(manifest) ->
        :claude_code

      true ->
        case read_json(manifest, :bom) do
          {:ok, %Object{} = data} ->
            if Object.has_key?(data, "$schema"), do: :agent_plugins, else: :claude_code

          _ ->
            :agent_plugins
        end
    end
  end

  # json.loads(path.read_text("utf-8-sig")) with :bom, or json.load of
  # open(path, encoding="utf-8") (a BOM is a JSON error there).
  defp read_json(path, bom) do
    with {:ok, bytes} <- File.read(path),
         true <- String.valid?(bytes) || {:error, :unicode} do
      case {bom, bytes} do
        {:no_bom, "\uFEFF" <> _} ->
          {:error, :json}

        _ ->
          case PyJSON.decode(String.replace_prefix(bytes, "\uFEFF", "")) do
            {:ok, data} -> {:ok, data}
            {:error, _} -> {:error, :json}
          end
      end
    end
  end

  defp load_manifest(:claude_code, dir) do
    found =
      Enum.find_value(@manifest_dirs, fn manifest_dir ->
        path = Path.join([dir, manifest_dir, "plugin.json"])
        if match?({:ok, _}, File.lstat(path)), do: path
      end)

    cond do
      found == nil ->
        name = Path.basename(dir)

        {:ok,
         %{
           name: name,
           version: "1.0.0",
           description: "Plugin loaded from #{name}",
           entry_command: nil
         }}

      not within?(found, dir) ->
        {:error, "Manifest #{found} resolves outside the plugin root"}

      true ->
        with {:ok, data} <- manifest_json(read_json(found, :no_bom), found),
             {:ok, manifest} <- claude_manifest(data) do
          {:ok, manifest}
        else
          {:error, message} -> {:error, "Failed to parse manifest #{found}: #{message}"}
        end
    end
  end

  defp load_manifest(:agent_plugins, dir) do
    path = Path.join(dir, "plugin.json")

    with true <-
           within?(path, dir) || {:error, "Manifest #{path} resolves outside the plugin root"},
         {:ok, data} <- agent_json(read_json(path, :bom), path),
         :ok <- schema_named(data, path) do
      data = drop_unknown(data, path)

      with :ok <- agent_schema(data) do
        {:ok,
         %{
           name: Object.get(data, "name"),
           version: Object.get(data, "version", "1.0.0"),
           description: Object.get(data, "description", ""),
           entry_command: entry_command(data, path)
         }}
      else
        {:error, message} -> {:error, "Invalid Agent Plugins manifest #{path}: #{message}"}
      end
    end
  end

  defp manifest_json({:ok, data}, _path), do: {:ok, data}
  defp manifest_json({:error, :json}, _path), do: {:error, "invalid JSON"}
  defp manifest_json({:error, reason}, _path), do: {:error, inspect(reason)}

  defp agent_json({:ok, %Object{} = data}, _path), do: {:ok, data}

  defp agent_json({:ok, other}, path),
    do: {:error, "Manifest #{path} must contain a JSON object, got #{py_type(other)}"}

  defp agent_json({:error, :json}, path), do: {:error, "Invalid JSON in #{path}"}
  defp agent_json({:error, _}, path), do: {:error, "Failed to read manifest #{path}"}

  defp schema_named(data, path) do
    case Object.get(data, "$schema") do
      @schema_url ->
        :ok

      other ->
        {:error,
         "Unsupported or missing $schema in #{path}: #{YAML.py_repr(other)}. Supported: #{@schema_url}"}
    end
  end

  # Unknown top-level fields and a non-object `extensions` are reported and
  # ignored; every other violation is fatal.
  defp drop_unknown(%Object{pairs: pairs} = data, path) do
    unknown = for {k, _} <- pairs, k not in @schema_fields, do: k

    data =
      if unknown != [] do
        Logger.warning(
          "Ignoring unknown top-level field(s) in #{path}: #{Enum.join(Enum.sort(unknown), ", ")}"
        )

        %Object{pairs: Enum.reject(pairs, fn {k, _} -> k in unknown end)}
      else
        data
      end

    case Object.fetch(data, "extensions") do
      {:ok, %Object{}} ->
        data

      {:ok, _} ->
        Logger.warning("Ignoring non-object 'extensions' in #{path}")
        %Object{pairs: Enum.reject(data.pairs, fn {k, _} -> k == "extensions" end)}

      :error ->
        data
    end
  end

  # The vendored plugin-1.0.0.schema.json, checked by hand.
  defp agent_schema(data) do
    name = Object.get(data, "name")

    cond do
      not Object.has_key?(data, "name") ->
        {:error, "'name' is a required property"}

      not is_binary(name) ->
        {:error, "#{YAML.py_repr(name)} is not of type 'string'"}

      length(String.to_charlist(name)) < 1 ->
        {:error, "'' should be non-empty"}

      length(String.to_charlist(name)) > 64 ->
        {:error, "#{YAML.py_repr(name)} is too long"}

      not Regex.match?(@name_pattern, name) ->
        {:error, "#{YAML.py_repr(name)} does not match the name pattern"}

      bad = Enum.find(~w(version description homepage repository license), &not_string?(data, &1)) ->
        {:error, "#{YAML.py_repr(Object.get(data, bad))} is not of type 'string'"}

      not valid_author?(Object.fetch(data, "author")) ->
        {:error, "invalid author"}

      not valid_keywords?(Object.fetch(data, "keywords")) ->
        {:error, "invalid keywords"}

      not valid_extensions?(Object.fetch(data, "extensions")) ->
        {:error, "invalid extensions"}

      true ->
        :ok
    end
  end

  defp not_string?(data, key) do
    case Object.fetch(data, key) do
      {:ok, value} -> not is_binary(value)
      :error -> false
    end
  end

  defp valid_author?(:error), do: true

  defp valid_author?({:ok, %Object{pairs: pairs}}),
    do: Enum.all?(pairs, fn {k, v} -> k in ~w(name email url) and is_binary(v) end)

  defp valid_author?(_), do: false

  defp valid_keywords?(:error), do: true
  defp valid_keywords?({:ok, list}) when is_list(list), do: Enum.all?(list, &is_binary/1)
  defp valid_keywords?(_), do: false

  defp valid_extensions?(:error), do: true

  defp valid_extensions?({:ok, %Object{pairs: pairs}}),
    do: Enum.all?(pairs, fn {_, v} -> is_struct(v, Object) end)

  defp valid_extensions?(_), do: false

  # _extension_manifest_fields: only our namespace's entry_command, when a
  # non-empty string.
  defp entry_command(data, path) do
    with %Object{} = extensions <- Object.get(data, "extensions", %Object{}),
         %Object{pairs: [_ | _]} = ours <- Object.get(extensions, @namespace) do
      case Object.get(ours, "entry_command") do
        command when is_binary(command) and command != "" ->
          command

        nil ->
          nil

        command when is_binary(command) ->
          nil

        other ->
          Logger.warning(
            "Ignoring non-string '#{@namespace}' entry_command in #{path}: #{YAML.py_repr(other)}"
          )

          nil
      end
    else
      _ -> nil
    end
  end

  # PluginManifest.model_validate(data), an author string parsed first.
  defp claude_manifest(%Object{} = data) do
    optional_string = fn key ->
      case Object.fetch(data, key) do
        {:ok, v} when is_binary(v) -> {:ok, v}
        {:ok, nil} when key == "entry_command" -> {:ok, nil}
        {:ok, _} -> :error
        :error -> :default
      end
    end

    with {:ok, name} <- required_string(data, "name"),
         {:ok, version} <- default(optional_string.("version"), "1.0.0"),
         {:ok, description} <- default(optional_string.("description"), ""),
         {:ok, entry_command} <- default(optional_string.("entry_command"), nil),
         true <- claude_author?(Object.fetch(data, "author")) || {:error, "invalid author"} do
      {:ok,
       %{name: name, version: version, description: description, entry_command: entry_command}}
    end
  end

  defp claude_manifest(other), do: {:error, "#{py_type(other)} is not a manifest object"}

  defp required_string(data, key) do
    case Object.fetch(data, key) do
      {:ok, v} when is_binary(v) -> {:ok, v}
      {:ok, _} -> {:error, "#{key}: Input should be a valid string"}
      :error -> {:error, "#{key}: Field required"}
    end
  end

  defp default({:ok, v}, _), do: {:ok, v}
  defp default(:default, v), do: {:ok, v}
  defp default(:error, _), do: {:error, "Input should be a valid string"}

  defp claude_author?(:error), do: true
  defp claude_author?({:ok, nil}), do: true
  defp claude_author?({:ok, author}) when is_binary(author), do: true

  defp claude_author?({:ok, %Object{} = author}) do
    match?(v when is_binary(v), Object.get(author, "name", "")) and
      Enum.all?(~w(email url), &match?(v when is_nil(v) or is_binary(v), Object.get(author, &1)))
  end

  defp claude_author?(_), do: false

  defp py_type(v) when is_list(v), do: "list"
  defp py_type(v) when is_binary(v), do: "str"
  defp py_type(v) when is_boolean(v), do: "bool"
  defp py_type(nil), do: "NoneType"
  defp py_type(v) when is_integer(v), do: "int"
  defp py_type(_), do: "float"

  ## Skills

  # PluginFormat.load_skills: the skills/ folder (its own .md files and its
  # subfolders' SKILL.md, sorted by source), else a root SKILL.md.
  defp load_skills(dir) do
    skills_dir = Path.join(dir, "skills")

    cond do
      match?({:ok, _}, File.lstat(skills_dir)) ->
        cond do
          not within?(skills_dir, dir) ->
            []

          not File.dir?(skills_dir) ->
            Logger.warning("Ignoring skills: #{skills_dir} is not a directory")
            []

          true ->
            {repo, knowledge, agent} =
              Loader.load_skills_from_dir(skills_dir, strict: false, recursive: false, root: dir)

            (repo ++ knowledge ++ agent)
            |> Enum.map(&elem(&1, 1))
            |> Enum.sort_by(&String.split(Model.get(&1, "source") || "", "/"))
        end

      (md = Loader.find_skill_md(dir)) && within?(md, dir) ->
        case Skill.load(md, skill_base_dir: dir, strict: false, skip_mcp: true) do
          {:ok, skill} ->
            [skill]

          {:error, message} ->
            Logger.warning("Failed to load root skill from #{dir}: #{message}")
            []
        end

      true ->
        []
    end
  end

  ## Commands

  # _read_command_definitions(root, plugin_dir)
  defp load_commands(format, dir) do
    root = if format == :agent_plugins, do: Path.join(dir, @namespace), else: dir
    commands_dir = Path.join(root, "commands")

    if File.dir?(commands_dir) and within?(commands_dir, dir) do
      for item <- Paths.iterdir(commands_dir),
          not File.dir?(item),
          String.downcase(Path.extname(item)) == ".md",
          Path.basename(item) not in ["README.md", "readme.md"],
          within?(item, dir),
          command = load_command(item),
          do: command
    else
      []
    end
  end

  # CommandDefinition.load(path)
  defp load_command(path) do
    with {:ok, text} <- Skill.read_text(path),
         {:ok, meta, _content} <- Frontmatter.load(text) do
      %{
        name: Paths.stem(path),
        description: YAML.py_str(Object.get(meta, "description", "")),
        source: Paths.py(path)
      }
    else
      {:error, message} ->
        Logger.warning("Failed to load command from #{path}: #{message}")
        nil
    end
  end

  defp within?(path, root) do
    Paths.resolves_within?(path, root) ||
      (Logger.warning("Denying #{path}: it resolves outside #{root}") && false)
  end
end
