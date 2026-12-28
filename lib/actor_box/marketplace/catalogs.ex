defmodule ActorBox.Marketplace.Catalogs do
  @moduledoc """
  The two public marketplace catalogs, read from the clone of the public
  extensions repository (`<persistence>/cache/skills/public-skills`,
  updated on a cache miss, a stale clone kept when the fetch fails):

  - `service_get_marketplace_catalog()` (`skills_service.py`): every plugin
    and standalone skill of the marketplace as `{name, description,
    source}`, plugins first and winning a name, a plugin's source written
    `<source>@<ref>/<subpath>` for the install route.
  - `service_get_plugins_marketplace_catalog()` (`plugins_service.py`): only
    true plugins (a source under `./plugins/`), with their coordinates and,
    for a folder in the clone, its path, skills and files.

  The marketplace is the repository's manifest (`Marketplace.load`), else
  `marketplaces/default.json`. Each catalog's entries are cached for 300 s
  (an empty result is not), and `POST /api/skills/sync` clears both; the
  `installed` flags are always read fresh, which saves the installed
  metadata as listing does. With the public catalog off both are empty.
  """

  require Logger

  alias ActorBox.Marketplace
  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Plugins
  alias ActorBox.Skills.{GitCache, Installed, Loader, Paths}

  @ttl_ms 300_000
  @skills_key {__MODULE__, :skills}
  @plugins_key {__MODULE__, :plugins}

  @doc "Drops both cached catalogs (`_invalidate_catalog_cache`, `invalidate_plugin_catalog_cache`)."
  def clear do
    :persistent_term.erase(@skills_key)
    :persistent_term.erase(@plugins_key)
    :ok
  end

  @doc "The skills catalog: `{:ok, [MarketplaceSkillInfo]}` or `{:unhandled, message}`."
  def skills do
    if Loader.public_catalog_enabled?() do
      with {:ok, entries} <- cached(@skills_key, &skill_entries/0) do
        installed = MapSet.new(Installed.list(), & &1["name"])

        {:ok,
         for {name, description, source} <- entries do
           PyJSON.object(
             name: name,
             description: description,
             source: source,
             installed: MapSet.member?(installed, name)
           )
         end}
      end
    else
      {:ok, []}
    end
  end

  @doc "The plugins catalog: `{:ok, [MarketplacePluginInfo]}` or `{:unhandled, message}`."
  def plugins do
    if Loader.public_catalog_enabled?() do
      with {:ok, entries} <- cached(@plugins_key, &plugin_entries/0) do
        installed = MapSet.new(Plugins.Installed.list(), & &1["name"])

        {:ok,
         for %Object{pairs: pairs} = entry <- entries do
           flag = MapSet.member?(installed, Object.get(entry, "name"))
           %Object{pairs: List.keystore(pairs, "installed", 0, {"installed", flag})}
         end}
      end
    else
      {:ok, []}
    end
  end

  defp cached(key, fetch) do
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(key, nil) do
      {stamp, entries} when now - stamp < @ttl_ms ->
        {:ok, entries}

      _ ->
        with {:ok, entries} <- fetch.() do
          if entries != [], do: :persistent_term.put(key, {now, entries})
          {:ok, entries}
        end
    end
  end

  # The clone, then the manifest, else the default marketplace file.
  defp marketplace do
    cache = Path.join([Paths.persistence_dir(), "cache", "skills"])
    File.mkdir_p!(cache)

    case GitCache.clone_or_update(
           Loader.public_repo(),
           Path.join(cache, "public-skills"),
           Loader.public_ref()
         ) do
      nil ->
        Logger.warning("Failed to access public extensions repository")
        :none

      repo ->
        case Marketplace.load(repo) do
          {:ok, marketplace} ->
            {:ok, marketplace}

          # `{**data}` raises a TypeError, which the fallback does not catch.
          {:unhandled, _} = unhandled ->
            unhandled

          {_, message} ->
            fallback(repo, message)
        end
    end
  end

  defp fallback(repo, message) do
    file = Path.join(repo, Loader.default_marketplace())

    if File.exists?(file) do
      with {:ok, data} <- Marketplace.read_json(file),
           {:ok, marketplace} <- Marketplace.validate(data, Paths.py(repo)) do
        {:ok, marketplace}
      else
        {:unhandled, _} = unhandled ->
          unhandled

        _ ->
          Logger.warning("Failed to load marketplace: #{message}")
          :none
      end
    else
      Logger.warning(
        "Failed to load marketplace via manifest discovery (#{message}); " <>
          "fallback file not found: #{file}"
      )

      :none
    end
  end

  # _fetch_catalog_entries
  defp skill_entries do
    case marketplace() do
      :none ->
        {:ok, []}

      {:unhandled, _} = unhandled ->
        unhandled

      {:ok, m} ->
        plugins =
          Enum.reduce_while(m.plugins, {:ok, []}, fn entry, {:ok, acc} ->
            case Marketplace.resolve_plugin_source(m, entry) do
              {:ok, source, ref, subpath} ->
                source = if ref not in [nil, ""], do: "#{source}@#{ref}", else: source
                source = if subpath not in [nil, ""], do: "#{source}/#{subpath}", else: source
                name = Object.get(entry, "name")
                item = {name, Object.get(entry, "description"), source}
                {:cont, {:ok, List.keystore(acc, name, 0, item)}}

              {:error, message} ->
                {:halt, {:unhandled, message}}
            end
          end)

        with {:ok, entries} <- plugins do
          {:ok,
           Enum.reduce(m.skills, entries, fn entry, acc ->
             name = Object.get(entry, "name")

             if List.keymember?(acc, name, 0),
               do: acc,
               else:
                 acc ++ [{name, Object.get(entry, "description"), Object.get(entry, "source")}]
           end)}
        end
    end
  end

  # _fetch_plugin_catalog_entries
  defp plugin_entries do
    case marketplace() do
      :none ->
        {:ok, []}

      {:unhandled, _} = unhandled ->
        unhandled

      {:ok, m} ->
        m.plugins
        |> Enum.filter(&Marketplace.plugin_source?(Object.get(&1, "source")))
        |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
          case Marketplace.resolve_plugin_source(m, entry) do
            {:ok, source, ref, subpath} ->
              {:cont, {:ok, acc ++ [plugin_entry(entry, source, ref, subpath)]}}

            {:error, message} ->
              {:halt, {:unhandled, message}}
          end
        end)
    end
  end

  defp plugin_entry(entry, source, ref, subpath) do
    contents =
      if ref == nil and subpath == nil and File.dir?(source) do
        case Plugins.Plugin.load(source) do
          {:ok, plugin} ->
            {Paths.py(source), Plugins.Plugin.skill_summaries(plugin),
             Plugins.Plugin.files(plugin.path)}

          {:error, message} ->
            Logger.warning("Failed to load plugin contents from #{source}: #{message}")
            nil
        end
      end

    {path, skills, files} = contents || {nil, nil, nil}

    PyJSON.object(
      name: Object.get(entry, "name"),
      description: Object.get(entry, "description"),
      source: source,
      ref: ref,
      repo_path: subpath,
      installed: false,
      path: path,
      skills: skills,
      files: files
    )
  end
end
