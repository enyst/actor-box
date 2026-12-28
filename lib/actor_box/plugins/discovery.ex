defmodule ActorBox.Plugins.Discovery do
  @moduledoc """
  `openhands.sdk.plugin.discovery`: the locally available plugins. User
  plugins are `~/.agents/plugins` then `<persistence>/plugins` (the
  installed store left out), then the enabled installed plugins; project
  plugins are `.agents/plugins` and `.openhands/plugins` of the working
  directory, then of its git root. Earlier folders win a name within each
  set, and a project plugin replaces a user plugin of the same name in its
  place. A folder that fails to load is logged and skipped.
  """

  require Logger

  alias ActorBox.Plugins.{Installed, Plugin}
  alias ActorBox.Skills.{Loader, Paths}

  @doc "`USER_PLUGINS_DIRS`."
  def user_dirs,
    do: [
      Path.join([Paths.home(), ".agents", "plugins"]),
      Path.join(Paths.persistence_dir(), "plugins")
    ]

  @doc """
  `load_available_plugins(work_dir, include_user, include_project)`: the
  plugins, in the merged dict's order.
  """
  def load_available(work_dir, opts \\ []) do
    user = if Keyword.get(opts, :include_user, false), do: load_user(), else: []

    project =
      if Keyword.get(opts, :include_project, false) and work_dir not in [nil, ""],
        do: load_project(work_dir),
        else: []

    (user ++ project)
    |> Enum.reduce([], fn plugin, acc ->
      List.keystore(acc, plugin.name, 0, {plugin.name, plugin})
    end)
    |> Enum.map(&elem(&1, 1))
  end

  @doc "`load_user_plugins()`."
  def load_user do
    installed = Paths.resolve(Installed.default_dir())

    {seen, all} =
      Enum.reduce(user_dirs(), {MapSet.new(), []}, fn dir, acc ->
        merge(load_dir(dir, [installed]), acc, dir)
      end)

    {_, all} =
      Enum.reduce(Installed.load_installed(), {seen, all}, fn plugin, {seen, all} ->
        if MapSet.member?(seen, plugin.name),
          do: {seen, all},
          else: {MapSet.put(seen, plugin.name), all ++ [plugin]}
      end)

    all
  end

  @doc "`load_project_plugins(work_dir)`."
  def load_project(work_dir) do
    work_dir = Paths.py(work_dir)
    git_root = Loader.find_git_root(work_dir)
    roots = if git_root && git_root != work_dir, do: [work_dir, git_root], else: [work_dir]

    {_, all} =
      for root <- roots,
          sub <- [".agents/plugins", ".openhands/plugins"],
          reduce: {MapSet.new(), []} do
        acc ->
          dir = Path.join(root, sub)
          merge(load_dir(dir, []), acc, dir)
      end

    all
  end

  defp merge(plugins, acc, dir) do
    Enum.reduce(plugins, acc, fn plugin, {seen, all} ->
      if MapSet.member?(seen, plugin.name) do
        Logger.warning("Skipping duplicate plugin '#{plugin.name}' from #{dir}")
        {seen, all}
      else
        {MapSet.put(seen, plugin.name), all ++ [plugin]}
      end
    end)
  end

  # _load_plugins_from_dir(plugins_dir, skip_dirs)
  defp load_dir(dir, skip) do
    if File.dir?(dir) do
      for item <- Paths.iterdir(dir),
          File.dir?(item),
          Paths.resolve(item) not in skip,
          plugin = load_plugin(item),
          do: plugin
    else
      []
    end
  end

  defp load_plugin(item) do
    case Plugin.load(item) do
      {:ok, plugin} ->
        plugin

      {:error, message} ->
        Logger.warning("Failed to load plugin from #{item}: #{message}")
        nil
    end
  end
end
