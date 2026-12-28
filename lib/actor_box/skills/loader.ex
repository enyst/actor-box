defmodule ActorBox.Skills.Loader do
  @moduledoc """
  Where skills come from (`openhands/sdk/skills/skill.py` and `utils.py`):
  `load_skills_from_dir` (`find_skill_md_directories`,
  `find_regular_md_files`, `load_and_categorize`), `load_user_skills` (with
  `load_installed_skills`), `load_project_skills` (`find_third_party_files`,
  `find_nested_third_party_files`, `_find_git_repo_root`),
  `load_public_skills` / `_load_public_skills` (`get_skills_cache_dir`,
  `update_skills_repository`, `is_skills_repo_pinned`,
  `load_marketplace_skill_names`, the process cache), `load_available_skills`,
  `public_skills_enabled` / `public_catalog_enabled`; and from the agent
  server's `skills_service.py`: `load_all_skills`, `discover_profile_skills`,
  `discover_public_skill_names`.

  Paths are injectable: `:home` (Python's `Path.home()`) and
  `:persistence_dir` (`get_user_persistence_dir()`, by default
  `OH_PERSISTENCE_DIR` or `~/.openhands`). The public repository is
  `EXTENSIONS_PATH` when set (read instead of a clone), else the clone in
  `<persistence>/cache/skills/public-skills` at `EXTENSIONS_REF` (default
  `main`); `OH_PUBLIC_SKILLS_ENABLED` turns it off. Both are read at call
  time (Python reads `EXTENSIONS_REF` at import).

  Differences: installed skills (`~/.openhands/skills/installed`) are read
  without rewriting their `.installed.json`; a marketplace's skills load in
  sorted name order (Python iterates a set, in hash-seeded order); the
  marketplace manifest is checked for its shape (name, owner, plugin names
  and sources), not by the full `Marketplace` model.
  """

  require Logger

  alias ActorBox.Settings.Model
  alias ActorBox.Skills.{GitCache, Paths, Skill}
  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  @public_repo "https://github.com/OpenHands/extensions"
  @default_marketplace "marketplaces/default.json"
  @cache_ttl_ms 60_000
  @cache_key {__MODULE__, :public_cache}

  @doc """
  `PUBLIC_SKILLS_REPO`, as the catalogs and `sync` fetch it. Tests point it
  at a local repository (application env `:public_skills_repo`), as the
  recorder patches the Python module's constant.
  """
  def public_repo, do: Application.get_env(:actor_box, :public_skills_repo, @public_repo)
  def default_marketplace, do: @default_marketplace

  @doc "`PUBLIC_SKILLS_REF`: `EXTENSIONS_REF`, default `main`."
  def public_ref, do: System.get_env("EXTENSIONS_REF", "main")

  ## One directory

  @doc """
  `load_skills_from_dir(skill_dir, strict, recursive, root, exclude_dirs)`:
  `{repo, knowledge, agent}`, each a list of `{name, skill}` in dict order (a
  later file of the same name replaces an earlier one in its place). A file
  that fails to load is logged and skipped. Options: `:strict` (default
  true), `:recursive` (default true; false takes only the folder's own
  `.md` files), `:root` (paths that resolve outside it are skipped, and so
  is a skill's `.mcp.json` there) and `:exclude_dirs`.
  """
  def load_skills_from_dir(skill_dir, opts \\ []) do
    skill_dir = Paths.py(skill_dir)
    strict = Keyword.get(opts, :strict, true)
    root = Keyword.get(opts, :root)
    skill_md_files = find_skill_md_directories(skill_dir, root)
    skill_md_dirs = Enum.map(skill_md_files, &Path.dirname/1)
    real_dir = Paths.resolve(skill_dir)

    rebased =
      for d <- Keyword.get(opts, :exclude_dirs, []),
          real = Paths.resolve(d),
          Paths.relative?(real, real_dir),
          do: Paths.py(Path.join(skill_dir, Paths.relative_to(real, real_dir)))

    regular =
      if Keyword.get(opts, :recursive, true),
        do: find_regular_md_files(skill_dir, skill_md_dirs ++ rebased, root),
        else: find_top_md_files(skill_dir, root)

    Enum.reduce(skill_md_files ++ regular, {[], [], []}, fn path, acc ->
      case Skill.load(path,
             skill_base_dir: skill_dir,
             strict: strict,
             skip_mcp: skip_mcp?(path, root)
           ) do
        {:ok, skill} ->
          categorize(acc, path, skill)

        {:error, message} ->
          Logger.warning("Failed to load skill from #{path}: #{message}")
          acc
      end
    end)
  end

  defp categorize({repo, knowledge, agent}, path, skill) do
    name = Model.get(skill, "name")

    cond do
      String.downcase(Path.basename(path)) == "skill.md" ->
        {repo, knowledge, put(agent, name, skill)}

      Model.get(skill, "trigger") == nil ->
        {put(repo, name, skill), knowledge, agent}

      true ->
        {repo, put(knowledge, name, skill), agent}
    end
  end

  # dict[name] = value: a known name keeps its place.
  defp put(dict, name, value) do
    if List.keymember?(dict, name, 0),
      do: List.keystore(dict, name, 0, {name, value}),
      else: dict ++ [{name, value}]
  end

  # load_and_categorize(..., root): a skill's .mcp.json outside the root is
  # not loaded.
  defp skip_mcp?(_path, nil), do: false

  defp skip_mcp?(path, root) do
    mcp = Path.join(Path.dirname(path), ".mcp.json")
    File.regular?(mcp) and not within?(mcp, root)
  end

  defp within?(_path, nil), do: true

  defp within?(path, root) do
    Paths.resolves_within?(path, root) ||
      (Logger.warning("Denying #{path}: it resolves outside #{root}") && false)
  end

  @doc """
  `find_skill_md_directories(skill_dir, root)`: each subdirectory's SKILL.md
  (any case), skipping what resolves outside `root`.
  """
  def find_skill_md_directories(skill_dir, root \\ nil) do
    if File.exists?(skill_dir) do
      for subdir <- Paths.iterdir(skill_dir),
          within?(subdir, root),
          File.dir?(subdir),
          md = find_skill_md(subdir),
          within?(md, root),
          do: md
    else
      []
    end
  end

  @doc "`find_skill_md(dir)`: the first file named SKILL.md in any case, sorted."
  def find_skill_md(dir) do
    if File.dir?(dir),
      do:
        Enum.find(
          Paths.iterdir(dir),
          &(File.regular?(&1) and String.downcase(Path.basename(&1)) == "skill.md")
        )
  end

  @doc "`find_regular_md_files(skill_dir, exclude_dirs, root=root)`, recursive."
  def find_regular_md_files(skill_dir, exclude_dirs, root \\ nil) do
    if File.exists?(skill_dir) do
      skill_dir
      |> Paths.rglob_md()
      |> Paths.sort()
      |> Enum.reject(fn f ->
        String.downcase(Path.basename(f)) in ["readme.md", "skill.md"] or
          Enum.any?(exclude_dirs, &Paths.relative?(f, &1))
      end)
      |> Enum.filter(&within?(&1, root))
    else
      []
    end
  end

  # find_regular_md_files(skill_dir, recursive=False, root=root): the
  # folder's own files matching `*.md` (case-sensitive, dotfiles included)
  # but a README.
  defp find_top_md_files(skill_dir, root) do
    if File.exists?(skill_dir) do
      for f <- Paths.iterdir(skill_dir),
          String.ends_with?(Path.basename(f), ".md"),
          File.regular?(f),
          String.downcase(Path.basename(f)) != "readme.md",
          within?(f, root),
          do: f
    else
      []
    end
  end

  # _load_and_merge_from_dirs: earlier directories win a name.
  defp load_and_merge(dirs, seen, all, label, exclude \\ []) do
    Enum.reduce(dirs, {seen, all}, fn dir, {seen, all} ->
      if File.exists?(dir) do
        {repo, knowledge, agent} = load_skills_from_dir(dir, exclude_dirs: exclude)

        Enum.reduce(repo ++ knowledge ++ agent, {seen, all}, fn {name, skill}, {seen, all} ->
          if MapSet.member?(seen, name) do
            Logger.warning("Skipping duplicate skill '#{name}' from #{dir}")
            {seen, all}
          else
            {MapSet.put(seen, name), all ++ [skill]}
          end
        end)
      else
        Logger.debug("#{label} directory does not exist: #{dir}")
        {seen, all}
      end
    end)
  end

  ## User skills

  @doc """
  `load_user_skills()`: `~/.agents/skills`, `<persistence>/skills`,
  `<persistence>/microagents` (earlier wins a name), then the enabled
  installed skills.
  """
  def load_user_skills(opts \\ []) do
    home = Keyword.get_lazy(opts, :home, &Paths.home/0)
    persistence = Keyword.get_lazy(opts, :persistence_dir, fn -> Paths.persistence_dir(home) end)
    installed = Path.join([persistence, "skills", "installed"])

    dirs = [
      Path.join([home, ".agents", "skills"]),
      Path.join(persistence, "skills"),
      Path.join(persistence, "microagents")
    ]

    {seen, all} =
      load_and_merge(Enum.map(dirs, &Paths.py/1), MapSet.new(), [], "user skills", [installed])

    {_, all} =
      Enum.reduce(load_installed_skills(installed), {seen, all}, fn skill, {seen, all} ->
        name = Model.get(skill, "name")

        if MapSet.member?(seen, name),
          do: {seen, all},
          else: {MapSet.put(seen, name), all ++ [skill]}
      end)

    all
  end

  @doc """
  `load_installed_skills()`: `list_installed_skills()` (which reconciles
  and saves `.installed.json`, as `ActorBox.Skills.Installed.list/1`), then
  each enabled skill whose directory exists, loaded from its SKILL.md (one
  that fails is logged and skipped).
  """
  def load_installed_skills(dir) do
    dir = Paths.resolve(dir)

    for info <- ActorBox.Skills.Installed.list(dir),
        info["enabled"],
        path = Path.join(dir, info["name"]),
        File.exists?(path),
        skill <- installed_skill(path, info["name"]),
        do: skill
  end

  defp installed_skill(path, name) do
    case ActorBox.Skills.Installed.load_dir(path) do
      {:ok, skill} ->
        [skill]

      {:invalid, message} ->
        Logger.warning("Failed to load installed extension '#{name}'; skipping it: #{message}")
        []
    end
  end

  ## Project skills

  @doc """
  `load_project_skills(work_dir)`: third-party files (AGENTS.md, CLAUDE.md,
  .cursorrules, ...) at the working directory and its git root, nested ones
  as path rules, then `.agents/skills`, `.openhands/skills` and
  `.openhands/microagents` of each; the working directory wins a name.
  """
  def load_project_skills(work_dir) do
    work_dir = Paths.py(work_dir)
    git_root = find_git_root(work_dir)

    roots =
      if git_root != nil and git_root != work_dir, do: [work_dir, git_root], else: [work_dir]

    {seen, all} =
      for root <- roots, path <- find_third_party_files(root), reduce: {MapSet.new(), []} do
        {seen, all} ->
          case Skill.load(path) do
            {:ok, skill} ->
              name = Model.get(skill, "name")

              if MapSet.member?(seen, name),
                do: {seen, all},
                else: {MapSet.put(seen, name), all ++ [skill]}

            {:error, message} ->
              Logger.warning("Failed to load third-party skill from #{path}: #{message}")
              {seen, all}
          end
      end

    {seen, all} =
      for {path, rel_dir} <- find_nested_third_party_files(work_dir), reduce: {seen, all} do
        {seen, all} ->
          with {:ok, content} <- Skill.read_text(path),
               {:ok, rule} <- Skill.nested_third_party(path, content, rel_dir) do
            name = Model.get(rule, "name")

            if MapSet.member?(seen, name),
              do: {seen, all},
              else: {MapSet.put(seen, name), all ++ [rule]}
          else
            {:error, message} ->
              Logger.warning("Failed to load nested third-party file #{path}: #{message}")
              {seen, all}
          end
      end

    dirs =
      Enum.flat_map(roots, fn root ->
        [
          Path.join([root, ".agents", "skills"]),
          Path.join([root, ".openhands", "skills"]),
          Path.join([root, ".openhands", "microagents"])
        ]
      end)

    {_, all} = load_and_merge(dirs, seen, all, "project skills")
    all
  end

  @doc "`_find_git_repo_root(path)`: the nearest ancestor holding a `.git` entry."
  def find_git_root(path) do
    path
    |> ancestors()
    |> Enum.find(&File.exists?(Path.join(&1, ".git")))
  end

  defp ancestors(path) do
    parent = Path.dirname(path)
    if parent == path, do: [path], else: [path | ancestors(parent)]
  end

  @doc "`find_third_party_files(root)`: AGENTS.md and the like at `root` (any case, one per name and real file)."
  def find_third_party_files(root) do
    targets = Map.keys(Skill.third_party_names())

    if File.exists?(root) do
      {files, _, _} =
        for item <- Paths.iterdir(root),
            File.regular?(item),
            String.downcase(Path.basename(item)) in targets,
            reduce: {[], MapSet.new(), MapSet.new()} do
          {files, names, reals} ->
            lower = String.downcase(Path.basename(item))
            real = Paths.resolve(item)

            cond do
              MapSet.member?(names, lower) ->
                Logger.warning(
                  "Duplicate third-party skill file ignored: #{item} (already found a file with name '#{lower}')"
                )

                {files, names, reals}

              MapSet.member?(reals, real) ->
                {files, names, reals}

              true ->
                {files ++ [item], MapSet.put(names, lower), MapSet.put(reals, real)}
            end
        end

      files
    else
      []
    end
  end

  @doc """
  `find_nested_third_party_files(work_dir)`: `{path, rel_dir}` of each
  third-party file below the top level, from `git ls-files` (or a walk
  skipping hidden and `node_modules` directories), sorted by directory.
  """
  def find_nested_third_party_files(work_dir) do
    if File.exists?(work_dir) do
      targets = Map.keys(Skill.third_party_names())
      rels = git_worktree_relpaths(work_dir) || walk_relpaths(work_dir, "")

      {found, _} =
        Enum.reduce(rels, {[], MapSet.new()}, fn rel, {found, reals} ->
          rel_dir = Path.dirname(rel)
          abs = Path.join(work_dir, rel)

          if String.downcase(Path.basename(rel)) in targets and rel_dir != "." and
               File.regular?(abs) do
            real = Paths.resolve(abs)

            if MapSet.member?(reals, real),
              do: {found, reals},
              else: {found ++ [{abs, rel_dir}], MapSet.put(reals, real)}
          else
            {found, reals}
          end
        end)

      Enum.sort_by(found, &elem(&1, 1))
    else
      []
    end
  end

  defp git_worktree_relpaths(work_dir) do
    try do
      out =
        GitCache.git_raw!(
          ["-C", work_dir, "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
          10
        )

      out |> String.split("\0") |> Enum.reject(&(&1 == "")) |> Enum.map(&Paths.py/1)
    catch
      {:git_error, _} -> nil
    end
  end

  # os.walk(work_dir) top-down: a directory's files (in listing order),
  # then its subdirectories, hidden ones, node_modules and symlinks pruned.
  defp walk_relpaths(dir, rel) do
    case File.ls(Path.join(dir, rel)) do
      {:ok, names} ->
        subs = Enum.map(names, &if(rel == "", do: &1, else: Path.join(rel, &1)))
        {dirs, files} = Enum.split_with(subs, &File.dir?(Path.join(dir, &1)))

        walked =
          Enum.flat_map(dirs, fn sub ->
            name = Path.basename(sub)
            symlink = match?({:ok, %{type: :symlink}}, File.lstat(Path.join(dir, sub)))

            if String.starts_with?(name, ".") or name == "node_modules" or symlink,
              do: [],
              else: walk_relpaths(dir, sub)
          end)

        files ++ walked

      {:error, _} ->
        []
    end
  end

  ## Public skills

  @doc "`public_skills_enabled()`: `OH_PUBLIC_SKILLS_ENABLED`, on unless false."
  def public_skills_enabled?, do: env_flag("OH_PUBLIC_SKILLS_ENABLED")

  @doc "`public_catalog_enabled()`: `OH_PUBLIC_CATALOG_ENABLED`, on unless false."
  def public_catalog_enabled?, do: env_flag("OH_PUBLIC_CATALOG_ENABLED")

  defp env_flag(name) do
    raw = name |> System.get_env("") |> ActorBox.Settings.Validators.py_strip()

    if raw == "" do
      true
    else
      case ActorBox.Lax.bool(raw) do
        {:ok, value} ->
          value

        _ ->
          Logger.warning(
            "Ignoring unrecognised #{name}=#{ActorBox.Settings.Validators.py_repr(raw)}; keeping it enabled"
          )

          true
      end
    end
  end

  @doc "`get_skills_cache_dir()`: `<persistence>/cache/skills`, created."
  def skills_cache_dir(opts \\ []) do
    dir = Path.join([persistence(opts), "cache", "skills"])
    File.mkdir_p!(dir)
    dir
  end

  defp persistence(opts) do
    Keyword.get_lazy(opts, :persistence_dir, fn ->
      Paths.persistence_dir(Keyword.get(opts, :home))
    end)
  end

  @doc """
  `load_public_skills(repo_url, ref, marketplace_path)`. Options `:repo_url`,
  `:ref`, `:marketplace_path` (default `marketplaces/default.json`, `nil`
  for every skill), `:persistence_dir`/`:home` (the cache's base), `:cache`
  (default true: the process cache, 60 s for a branch, for good for a tag
  or commit).
  """
  def load_public_skills(opts \\ []) do
    repo_url = Keyword.get(opts, :repo_url, @public_repo)

    if repo_url == @public_repo and not public_skills_enabled?() do
      Logger.info("Public skills are disabled by OH_PUBLIC_SKILLS_ENABLED")
      []
    else
      do_load_public(
        repo_url,
        Keyword.get_lazy(opts, :ref, &public_ref/0),
        Keyword.get(opts, :marketplace_path, @default_marketplace),
        opts
      )
    end
  end

  defp local_path(repo_url) do
    case System.get_env("EXTENSIONS_PATH") do
      path when path not in [nil, ""] and repo_url == @public_repo ->
        Path.expand(path) |> Paths.py()

      _ ->
        nil
    end
  end

  defp do_load_public(repo_url, ref, marketplace, opts) do
    local = local_path(repo_url)
    key = {local || repo_url, ref, marketplace}
    use_cache = Keyword.get(opts, :cache, true)
    now = System.monotonic_time(:millisecond)

    case use_cache && Map.get(:persistent_term.get(@cache_key, %{}), key) do
      {stamp, skills} when stamp == :infinity or now - stamp < @cache_ttl_ms ->
        skills

      _ ->
        {skills, pinned} = read_public(repo_url, ref, marketplace, local, opts)
        Logger.info("Loaded #{length(skills)} public skills")

        if skills != [] and use_cache do
          stamp = if pinned, do: :infinity, else: now

          :persistent_term.put(
            @cache_key,
            Map.put(:persistent_term.get(@cache_key, %{}), key, {stamp, skills})
          )
        end

        skills
    end
  end

  @doc "`_invalidate_public_skills_cache()`."
  def clear_public_cache, do: :persistent_term.erase(@cache_key)

  defp read_public(repo_url, ref, marketplace, local, opts) do
    {repo, pinned} =
      if local != nil do
        {local, false}
      else
        case GitCache.clone_or_update(
               repo_url,
               Path.join(skills_cache_dir(opts), "public-skills"),
               ref
             ) do
          nil -> {nil, false}
          repo -> {repo, GitCache.pinned?(repo, ref)}
        end
      end

    cond do
      repo == nil ->
        Logger.warning("Failed to access public skills repository")
        {[], false}

      not File.exists?(Path.join(repo, "skills")) ->
        Logger.warning("Skills directory not found in repository: #{Path.join(repo, "skills")}")
        {[], pinned}

      true ->
        skills_dir = Path.join(repo, "skills")
        names = if marketplace, do: load_marketplace_skill_names(repo, marketplace)

        if marketplace != nil and names == nil and marketplace != @default_marketplace do
          Logger.warning("Configured marketplace path could not be loaded: #{marketplace}")
          {[], pinned}
        else
          files =
            if names != nil do
              for name <- Enum.sort(names),
                  file = marketplace_file(skills_dir, name),
                  file != nil,
                  do: file
            else
              md = find_skill_md_directories(skills_dir)
              md ++ find_regular_md_files(skills_dir, Enum.map(md, &Path.dirname/1))
            end

          Logger.info("Found #{length(files)} skill files in public skills repository")

          skills =
            Enum.flat_map(files, fn file ->
              case Skill.load(file, skill_base_dir: repo) do
                {:ok, skill} ->
                  [skill]

                {:error, message} ->
                  Logger.warning("Failed to load skill from #{Path.basename(file)}: #{message}")
                  []
              end
            end)

          {skills, pinned}
        end
    end
  end

  defp marketplace_file(skills_dir, name) do
    skill_md = Path.join([skills_dir, name, "SKILL.md"])
    legacy = Path.join(skills_dir, name <> ".md")

    cond do
      File.exists?(skill_md) -> skill_md
      File.exists?(legacy) -> legacy
      true -> nil
    end
  end

  @doc """
  `load_marketplace_skill_names(repo_path, marketplace_path)`: the plugin
  names of the marketplace manifest, or `nil` when it is missing or invalid.
  """
  def load_marketplace_skill_names(repo, marketplace) do
    file = Path.join(repo, marketplace)

    if File.exists?(file) do
      with {:ok, bytes} <- File.read(file),
           {:ok, %Object{} = data} <- PyJSON.decode(bytes),
           {:ok, names} <- marketplace_names(data) do
        names
      else
        _ ->
          Logger.warning("Failed to load marketplace #{file}")
          nil
      end
    end
  end

  defp marketplace_names(data) do
    owner = Object.get(data, "owner")
    plugins = Object.get(data, "plugins", [])
    skills = Object.get(data, "skills", [])

    entry? = fn
      %Object{} = e ->
        is_binary(Object.get(e, "name")) and
          (is_binary(Object.get(e, "source")) or
             (is_struct(Object.get(e, "source"), Object) and
                is_binary(Object.get(Object.get(e, "source"), "source"))))

      _ ->
        false
    end

    if is_binary(Object.get(data, "name")) and is_struct(owner, Object) and
         is_binary(Object.get(owner, "name")) and is_list(plugins) and is_list(skills) and
         Enum.all?(plugins, entry?) and Enum.all?(skills, entry?) do
      {:ok, plugins |> Enum.map(&Object.get(&1, "name")) |> MapSet.new()}
    else
      :error
    end
  end

  ## Merged catalogs

  @doc """
  `load_available_skills(work_dir, include_user=, include_project=,
  include_public=, marketplace_path=)`: a list of `{name, skill}` in dict
  order, public then user then project (a later source replaces a name in
  its place). Options also carry `:home`, `:persistence_dir`, `:cache`.
  """
  def load_available_skills(work_dir, opts \\ []) do
    public =
      if Keyword.get(opts, :include_public, false),
        do:
          load_public_skills(
            Keyword.take(opts, [:marketplace_path, :persistence_dir, :home, :cache, :ref])
          ),
        else: []

    user = if Keyword.get(opts, :include_user, false), do: load_user_skills(opts), else: []

    project =
      if Keyword.get(opts, :include_project, false) and work_dir not in [nil, ""],
        do: load_project_skills(work_dir),
        else: []

    Enum.reduce(public ++ user ++ project, [], fn skill, acc ->
      put(acc, Model.get(skill, "name"), skill)
    end)
  end

  @doc """
  `skills_service.load_all_skills(...)`: `{:ok, %{skills: [...], sources:
  %{...}}}`, sandbox < registered marketplaces < public and user < org <
  project. Options: `:load_public`, `:load_user`, `:load_project`,
  `:load_org`, `:project_dir`, `:org_repos` (`[{url, name}]`),
  `:sandbox_exposed_urls` (`[%{name, url, port}]`), `:marketplace_path`,
  `:registered_marketplaces` (only their count matters here) and
  `:load_registered_marketplaces`. Loading registered marketplaces answers
  `{:error, "Not implemented in actor-box yet: ..."}`.
  """
  def load_all_skills(opts \\ []) do
    load_public = Keyword.get(opts, :load_public, true)

    load_registered =
      case Keyword.get(opts, :load_registered_marketplaces) do
        nil -> load_public
        value -> value
      end

    if load_registered and Keyword.get(opts, :auto_load_marketplaces, 0) > 0 do
      {:error, "Not implemented in actor-box yet: registered marketplace skills"}
    else
      sandbox =
        case sandbox_skill(Keyword.get(opts, :sandbox_exposed_urls) || []) do
          nil -> []
          skill -> [skill]
        end

      load_project = Keyword.get(opts, :load_project, true)
      project_dir = Keyword.get(opts, :project_dir)

      base =
        load_available_skills(
          nil,
          Keyword.merge(opts,
            include_user: Keyword.get(opts, :load_user, true),
            include_project: false,
            include_public: load_public,
            marketplace_path: Keyword.get(opts, :marketplace_path, @default_marketplace)
          )
        )

      org_repos = Keyword.get(opts, :org_repos) || []

      org =
        if Keyword.get(opts, :load_org, true) and org_repos != [] do
          skills =
            merge_skills(Enum.map(org_repos, fn {url, name} -> load_org_skills(url, name) end))

          Logger.info("Loaded #{length(skills)} organization skills")
          skills
        else
          []
        end

      project =
        load_available_skills(
          if(load_project, do: project_dir),
          Keyword.merge(opts,
            include_user: false,
            include_project: load_project,
            include_public: false
          )
        )

      skills =
        merge_skills([
          sandbox,
          [],
          Enum.map(base, &elem(&1, 1)),
          org,
          Enum.map(project, &elem(&1, 1))
        ])

      Logger.info("Loaded #{length(skills)} skills")

      {:ok,
       %{
         skills: skills,
         sources:
           PyJSON.object(
             sandbox: length(sandbox),
             registered_marketplaces: 0,
             sdk_base: length(base),
             org: length(org),
             project: length(project)
           )
       }}
    end
  end

  @work_hosts "The user has access to the following hosts for accessing " <>
                "a web application, each of which has a corresponding port:\n"

  @doc """
  `create_sandbox_skill(exposed_urls)`: the always-on `work_hosts` skill
  listing the `WORKER_` URLs, or `nil` when there are none.
  """
  def sandbox_skill(urls) do
    case Enum.filter(urls, &String.starts_with?(&1.name, "WORKER_")) do
      [] ->
        nil

      workers ->
        hosts = Enum.map_join(workers, "\n", &"* #{&1.url} (port #{&1.port})")

        {:ok, skill} =
          Skill.build(
            name: "work_hosts",
            content: @work_hosts <> hosts,
            trigger: nil,
            source: nil
          )

        skill
    end
  end

  @doc """
  `load_org_skills_from_url(org_repo_url, org_name)`: a shallow clone into
  a fresh temporary directory (removed afterwards), then the skills of its
  `skills/` and, for names not seen yet, `microagents/`. A failed clone
  is an empty list; Git's output is never logged (it may hold credentials).
  """
  def load_org_skills(url, org_name) do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "openhands_org_skills_#{org_name}_#{System.unique_integer([:positive])}"
      )

    Logger.info("Cloning organization skills repository for #{org_name}")

    try do
      if clone_org(url, tmp) do
        from_skills = org_dir_skills(Path.join(tmp, "skills"))

        from_micro =
          org_dir_skills(Path.join(tmp, "microagents"))
          |> Enum.reduce(
            {[], MapSet.new(Enum.map(from_skills, &Model.get(&1, "name")))},
            fn skill, {acc, seen} ->
              name = Model.get(skill, "name")

              if MapSet.member?(seen, name),
                do: {acc, seen},
                else: {acc ++ [skill], MapSet.put(seen, name)}
            end
          )
          |> elem(0)

        skills = from_skills ++ from_micro
        Logger.info("Loaded #{length(skills)} organization skills for #{org_name}")
        skills
      else
        []
      end
    after
      File.rm_rf(tmp)
    end
  end

  defp clone_org(url, dest) do
    env =
      ActorBox.Tools.Terminal.Env.sanitized()
      |> Map.put("GIT_TERMINAL_PROMPT", "0")
      |> Enum.to_list()

    timeout = System.find_executable("timeout")
    git = System.find_executable("git") || "git"

    {cmd, args} =
      if timeout,
        do: {timeout, ["-s", "KILL", "120", git, "clone", "--depth", "1", url, dest]},
        else: {git, ["clone", "--depth", "1", url, dest]}

    case System.cmd(cmd, args, env: env, stderr_to_stdout: true, cd: System.tmp_dir!()) do
      {_, 0} ->
        true

      {_, 137} when timeout != nil ->
        Logger.warning("Git clone timed out for organization repository #{org_name_of(dest)}")
        false

      _ ->
        Logger.debug("Organization repository not found or access denied")
        false
    end
  end

  defp org_name_of(dest),
    do:
      dest
      |> Path.basename()
      |> String.replace_prefix("openhands_org_skills_", "")
      |> String.replace(~r/_\d+$/, "")

  defp org_dir_skills(dir) do
    if File.exists?(dir) do
      {repo, knowledge, agent} = load_skills_from_dir(dir)
      Enum.map(repo ++ knowledge ++ agent, &elem(&1, 1))
    else
      []
    end
  end

  @doc "`skills_service.merge_skills(lists)`: later lists replace a name in its place."
  def merge_skills(lists) do
    lists
    |> Enum.concat()
    |> Enum.reduce([], fn skill, acc ->
      name = Model.get(skill, "name")

      if List.keymember?(acc, name, 0),
        do: Logger.info("Overriding skill '#{name}' from earlier source with later source")

      put(acc, name, skill)
    end)
    |> Enum.map(&elem(&1, 1))
  end

  @doc """
  `discover_profile_skills()`: the user and public skills a profile launch
  starts from (the `disabled_skills` deny-list applies later).
  """
  def discover_profile_skills(opts \\ []) do
    {:ok, %{skills: skills}} =
      load_all_skills(
        Keyword.merge(opts,
          load_public: true,
          load_user: true,
          load_org: false,
          load_project: false
        )
      )

    skills
  end

  @doc """
  `discover_public_skill_names()`: the public skills' names that no user
  skill shadows.
  """
  def discover_public_skill_names(opts \\ []) do
    public =
      load_available_skills(nil, Keyword.merge(opts, include_public: true))
      |> Enum.map(&elem(&1, 0))

    user =
      load_available_skills(nil, Keyword.merge(opts, include_user: true))
      |> Enum.map(&elem(&1, 0))

    MapSet.difference(MapSet.new(public), MapSet.new(user))
  end
end
