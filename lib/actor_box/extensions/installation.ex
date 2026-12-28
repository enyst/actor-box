defmodule ActorBox.Extensions.Installation do
  @moduledoc """
  The SDK's generic `InstallationManager`
  (`openhands.sdk.extensions.installation`), shared by installed skills and
  installed plugins: extensions copied into `<dir>/<name>` and tracked in
  its `.installed.json` (`InstallationMetadata`, `model_dump_json(indent=2)`).

  Every operation works as the SDK's does, including when the metadata is
  saved: a session saves on a normal exit, also when it answers "not
  installed", and a list or an enable reconciles the metadata with the
  directories first (tracked entries whose directory is gone are dropped,
  untracked directories named as their extension are added with source
  `local`). Metadata that does not validate is read as empty (and logged).

  `iface` is the `InstallationInterface`: a module with `load_dir/1`
  (`{:ok, extension}` or `{:invalid, message}`) and `info/1` (the
  extension's `name`, `version` and `description`, string keys).

  Infos are maps with string keys in `InstallationInfo`'s field order.
  """

  require Logger

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Skills.{Fetch, Paths}

  @name ~r/\A[a-z0-9]+(?:-[a-z0-9]+)*\z/
  @metadata ".installed.json"
  @fields ~w(name version description enabled source requested_ref resolved_ref repo_path installed_at install_path)
  @response_fields ~w(name version description enabled source resolved_ref repo_path installed_at install_path)

  @doc "The installation manager's fetch cache: `<persistence>/cache/extensions`."
  def cache_dir, do: Path.join([Paths.persistence_dir(), "cache", "extensions"])

  @doc "`Installed*Response.from_*_info(info)`: the fields every response shares."
  def response(info), do: PyJSON.object(Enum.map(@response_fields, &{&1, info[&1]}))

  @doc "`validate_extension_name(name)`: `:ok` or `{:invalid_name, message}` (a ValueError)."
  def validate_name(name) do
    if Regex.match?(@name, name),
      do: :ok,
      else:
        {:invalid_name,
         "Invalid extension name. Expected kebab-case, got #{ActorBox.Settings.Validators.py_repr(name)}."}
  end

  ## Operations

  @doc """
  `InstallationManager.install(source, ref, repo_path, force)`: `{:ok, info}`,
  `{:exists, message}` (FileExistsError), `{:fetch_error, message}`,
  `{:invalid, message}` (the interface's load error) or `{:invalid_name, message}`.
  """
  def install(iface, dir, source, ref, repo_path, force, root_name \\ nil) do
    Logger.info("Fetching extension from #{ActorBox.Skills.GitCache.redact(source)}")

    with {:fetched, {:ok, fetched, resolved}} <-
           {:fetched, Fetch.fetch(source, cache_dir(), ref, repo_path)},
         {:ok, ext} <- load_fetched(iface, fetched, source, repo_path, root_name),
         name = iface.info(ext)["name"],
         :ok <- validate_name(name),
         install_path = Path.join(dir, name),
         :ok <- check_free(install_path, name, force) do
      if File.exists?(install_path) do
        Logger.info("Removing existing installation of '#{name}'")
        File.rm_rf!(install_path)
      end

      Logger.info("Installing extension '#{name}' to #{install_path}")
      File.mkdir_p!(dir)
      copy_tree!(fetched, install_path)

      info =
        from_extension(iface, ext, source, install_path,
          requested_ref: ref,
          resolved_ref: resolved,
          repo_path: repo_path
        )

      info =
        session(dir, fn entries ->
          info =
            case List.keyfind(entries, name, 0) do
              {_, existing} -> %{info | "enabled" => existing["enabled"]}
              nil -> info
            end

          {List.keystore(entries, name, 0, {name, info}), info}
        end)

      Logger.info("Successfully installed extension '#{name}' v#{info["version"]}")
      {:ok, info}
    else
      {:fetched, {:error, message}} -> {:fetch_error, message}
      other -> other
    end
  end

  defp check_free(install_path, name, force) do
    if File.exists?(install_path) and not force,
      do:
        {:exists,
         "Extension '#{name}' is already installed at #{install_path}. Use force=True to overwrite."},
      else: :ok
  end

  # shutil.copytree(src, dst): symlinks followed.
  defp copy_tree!(from, to) do
    case System.cmd("cp", ["-RL", "--", from, to], stderr_to_stdout: true) do
      {_, 0} -> :ok
      {out, _} -> raise File.CopyError, reason: :eio, source: from, destination: to, action: out
    end
  end

  # _load_fetched: a repository root (a remote source without a subpath) is
  # loaded from a copy named after the repository, without its .git.
  defp load_fetched(iface, fetched, source, repo_path, root_name) do
    {:ok, type, url, repo_path} = Fetch.resolve_source(source, repo_path)

    if repo_path not in [nil, ""] or type == :local do
      iface.load_dir(fetched)
    else
      staging =
        Path.join(System.tmp_dir!(), "actor-box-extension-#{System.unique_integer([:positive])}")

      load_path = Path.join(staging, root_name || Fetch.extract_repo_name(url))

      try do
        File.mkdir_p!(staging)
        copy_without_git!(fetched, load_path)
        iface.load_dir(load_path)
      after
        File.rm_rf(staging)
      end
    end
  end

  @doc "`uninstall(name)`: whether it was tracked (and so removed)."
  def uninstall(dir, name) do
    session(dir, fn entries ->
      if List.keymember?(entries, name, 0) do
        path = Path.join(dir, name)

        if File.exists?(path) do
          Logger.info("Uninstalling extension '#{name}' from #{path}")
          File.rm_rf!(path)
        else
          Logger.warning("Extension '#{name}' was tracked but #{path} is missing")
        end

        Logger.info("Successfully uninstalled extension '#{name}'")
        {List.keydelete(entries, name, 0), true}
      else
        Logger.warning("Extension '#{name}' is not installed")
        {entries, false}
      end
    end)
  end

  @doc "`enable(name)` / `disable(name)`: whether it is installed."
  def set_enabled(iface, dir, name, enabled) do
    if File.dir?(dir) do
      session(dir, fn entries ->
        {entries, _} = sync(iface, entries, dir)
        path = Path.join(dir, name)

        case List.keyfind(entries, name, 0) do
          nil ->
            Logger.warning("Extension '#{name}' is not installed")
            {entries, false}

          {_, info} ->
            cond do
              not File.exists?(path) ->
                {entries, false}

              info["enabled"] == enabled ->
                {entries, true}

              true ->
                state = if enabled, do: "enabled", else: "disabled"
                Logger.info("Successfully #{state} extension '#{name}'")
                {List.keystore(entries, name, 0, {name, %{info | "enabled" => enabled}}), true}
            end
        end
      end)
    else
      Logger.warning("Installation directory does not exist: #{dir}")
      false
    end
  end

  @doc "`list_installed()`: the reconciled infos (the metadata saved)."
  def list(iface, dir) do
    if File.dir?(dir), do: session(dir, &sync(iface, &1, dir)), else: []
  end

  @doc "`get(name)`: the tracked info, `nil` when its directory is gone."
  def get(dir, name) do
    case List.keyfind(load_metadata(dir), name, 0) do
      {_, info} -> if File.exists?(Path.join(dir, name)), do: info
      nil -> nil
    end
  end

  @doc "`update(name)`: reinstalled from its source with no ref; `nil` when not installed."
  def update(iface, dir, name) do
    case get(dir, name) do
      nil ->
        Logger.warning("Extension #{name} not installed")
        nil

      info ->
        Logger.info(
          "Updating extension #{name} from #{ActorBox.Skills.GitCache.redact(info["source"])}"
        )

        install(iface, dir, info["source"], nil, info["repo_path"], true, name)
    end
  end

  @doc """
  `InstallationManager.load_installed()`: each enabled extension, loaded
  (after `list/2`, which saves the metadata); one that fails to load is
  logged and skipped.
  """
  def load_installed(iface, dir) do
    for info <- list(iface, dir),
        info["enabled"],
        path = Path.join(dir, info["name"]),
        File.exists?(path),
        ext = load_or_skip(iface, path, info["name"]),
        do: ext
  end

  defp load_or_skip(iface, path, name) do
    case iface.load_dir(path) do
      {:ok, ext} ->
        ext

      {:invalid, message} ->
        Logger.warning("Failed to load installed extension '#{name}'; skipping it: #{message}")
        nil
    end
  end

  # shutil.copytree(src, dst, symlinks=True, ignore=ignore_patterns(".git")):
  # links copied as links, no `.git` entry at any depth.
  defp copy_without_git!(from, to) do
    File.cp_r!(from, to)
    remove_git!(to)
  end

  defp remove_git!(dir) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory}} ->
        for name <- File.ls!(dir) do
          path = Path.join(dir, name)
          if name == ".git", do: File.rm_rf!(path), else: remove_git!(path)
        end

      _ ->
        :ok
    end
  end

  ## Metadata

  # MetadataSession: `fun` gets the entries and answers {entries, result};
  # the entries are saved afterwards.
  defp session(dir, fun) do
    {entries, result} = fun.(load_metadata(dir))
    save(dir, entries)
    result
  end

  # MetadataSession.sync(): {entries, valid ++ discovered}.
  defp sync(iface, entries, dir) do
    {entries, valid} =
      Enum.reduce(entries, {[], []}, fn {name, info}, {kept, valid} ->
        cond do
          validate_name(name) != :ok ->
            Logger.warning(
              "Invalid tracked extension name #{ActorBox.Settings.Validators.py_repr(name)}, removing"
            )

            {kept, valid}

          File.exists?(Path.join(dir, name)) ->
            {kept ++ [{name, info}], valid ++ [info]}

          true ->
            Logger.warning("Extension #{name} directory missing, removing from metadata")
            {kept, valid}
        end
      end)

    {entries, discovered} =
      dir
      |> Paths.iterdir()
      |> Enum.sort_by(&Path.basename/1)
      |> Enum.reduce({entries, []}, fn item, {entries, found} ->
        name = Path.basename(item)

        with true <- File.dir?(item) and not String.starts_with?(name, "."),
             false <- List.keymember?(entries, name, 0),
             :ok <- validate_name(name),
             {:ok, ext} <- iface.load_dir(item),
             true <- iface.info(ext)["name"] == name || mismatch(name, iface.info(ext)["name"]) do
          info = from_extension(iface, ext, "local", item, [])
          Logger.info("Discovered untracked extension: #{name}")
          {entries ++ [{name, info}], found ++ [info]}
        else
          _ -> {entries, found}
        end
      end)

    {entries, valid ++ discovered}
  end

  defp mismatch(name, manifest_name) do
    Logger.warning(
      "Skipping extension directory because manifest name doesn't match directory name: " <>
        "dir=#{inspect(name)}, manifest=#{inspect(manifest_name)}"
    )

    false
  end

  # InstallationInfo.from_extension
  defp from_extension(iface, ext, source, install_path, opts) do
    fields = iface.info(ext)

    %{
      "name" => fields["name"],
      "version" => fields["version"],
      "description" => fields["description"] || "",
      "enabled" => true,
      "source" => source,
      "requested_ref" => opts[:requested_ref],
      "resolved_ref" => opts[:resolved_ref],
      "repo_path" => opts[:repo_path],
      "installed_at" => now(),
      "install_path" => Paths.py(install_path)
    }
  end

  # datetime.now(UTC).isoformat()
  defp now do
    dt = DateTime.utc_now()
    base = Calendar.strftime(dt, "%Y-%m-%dT%H:%M:%S")
    {us, _} = dt.microsecond
    frac = if us == 0, do: "", else: "." <> String.pad_leading(Integer.to_string(us), 6, "0")
    base <> frac <> "+00:00"
  end

  @doc "`InstallationMetadata.load_from_dir(dir)`: `[{name, info}]`, empty when missing or invalid."
  def load_metadata(dir) do
    path = Path.join(dir, @metadata)

    with {:ok, bytes} <- File.read(path),
         {:ok, %Object{} = data} <- PyJSON.decode(bytes),
         {:ok, entries} <- entries(data) do
      entries
    else
      {:error, :enoent} ->
        []

      _ ->
        if File.exists?(path),
          do: Logger.warning("Failed to load installed extension metadata: invalid #{@metadata}")

        []
    end
  end

  defp entries(data) do
    legacy =
      Enum.reduce(~w(plugins skills), {:ok, []}, fn key, acc ->
        case {acc, Object.fetch(data, key)} do
          {{:ok, pairs}, {:ok, %Object{pairs: more}}} ->
            Logger.warning("Migrating legacy #{inspect(key)} key to 'extensions'")
            {:ok, merge(pairs, more)}

          {acc, :error} ->
            acc

          _ ->
            :error
        end
      end)

    own =
      case Object.get(data, "extensions") do
        %Object{pairs: pairs} -> {:ok, pairs}
        nil -> {:ok, []}
        _ -> :error
      end

    with {:ok, legacy} <- legacy,
         {:ok, own} <- own do
      Enum.reduce_while(merge(legacy, own), {:ok, []}, fn {name, value}, {:ok, acc} ->
        case info(value) do
          {:ok, info} -> {:cont, {:ok, acc ++ [{name, info}]}}
          :error -> {:halt, :error}
        end
      end)
    end
  end

  defp merge(pairs, more),
    do: Enum.reduce(more, pairs, fn {k, v}, acc -> List.keystore(acc, k, 0, {k, v}) end)

  # InstallationInfo.model_validate (extra keys ignored).
  defp info(%Object{} = v) do
    get = fn key, default -> Object.get(v, key, default) end
    string? = &is_binary/1
    optional? = &(&1 == nil or is_binary(&1))

    info = %{
      "name" => get.("name", :missing),
      "version" => get.("version", ""),
      "description" => get.("description", ""),
      "enabled" => get.("enabled", true),
      "source" => get.("source", :missing),
      "requested_ref" => get.("requested_ref", nil),
      "resolved_ref" => get.("resolved_ref", nil),
      "repo_path" => get.("repo_path", nil),
      "installed_at" => get.("installed_at", :now),
      "install_path" => get.("install_path", :missing)
    }

    info = if info["installed_at"] == :now, do: %{info | "installed_at" => now()}, else: info

    if Enum.all?(
         ~w(name version description source installed_at install_path),
         &string?.(info[&1])
       ) and
         is_boolean(info["enabled"]) and
         Enum.all?(~w(requested_ref resolved_ref repo_path), &optional?.(info[&1])) do
      {:ok, %{info | "install_path" => Paths.py(info["install_path"])}}
    else
      :error
    end
  end

  defp info(_), do: :error

  defp save(dir, entries) do
    File.mkdir_p!(dir)

    extensions =
      PyJSON.object(
        Enum.map(entries, fn {name, info} ->
          {name, PyJSON.object(Enum.map(@fields, &{&1, info[&1]}))}
        end)
      )

    File.write!(Path.join(dir, @metadata), pretty(PyJSON.object(extensions: extensions), 0))
  end

  # model_dump_json(indent=2): UTF-8 kept, two-space indents.
  defp pretty(%Object{pairs: []}, _), do: "{}"

  defp pretty(%Object{pairs: pairs}, level) do
    pad = "\n" <> String.duplicate("  ", level + 1)

    "{" <>
      Enum.map_join(pairs, ",", fn {k, v} ->
        pad <> PyJSON.encode!(k) <> ": " <> pretty(v, level + 1)
      end) <>
      "\n" <> String.duplicate("  ", level) <> "}"
  end

  defp pretty(value, _), do: PyJSON.encode!(value)
end
