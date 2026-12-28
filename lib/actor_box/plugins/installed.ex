defmodule ActorBox.Plugins.Installed do
  @moduledoc """
  The SDK's installed plugins (`openhands.sdk.plugin.installed`): plugins
  copied into `<persistence>/plugins/installed/<name>`, managed by the
  generic `ActorBox.Extensions.Installation` with this module as the
  `PluginInstallationInterface`.
  """

  alias ActorBox.Extensions.Installation
  alias ActorBox.Plugins.Plugin
  alias ActorBox.Skills.Paths

  @doc "`DEFAULT_INSTALLED_PLUGINS_DIR`: `<persistence>/plugins/installed`."
  def default_dir, do: Path.join([Paths.persistence_dir(), "plugins", "installed"])

  @doc "`install_plugin(source, ref, repo_path, force)`: see `Installation.install/7`."
  def install(source, ref, repo_path, force, dir \\ default_dir()),
    do: Installation.install(__MODULE__, dir, source, ref, repo_path, force)

  @doc "`uninstall_plugin(name)`."
  def uninstall(name, dir \\ default_dir()), do: Installation.uninstall(dir, name)

  @doc "`enable_plugin(name)` / `disable_plugin(name)`."
  def set_enabled(name, enabled, dir \\ default_dir()),
    do: Installation.set_enabled(__MODULE__, dir, name, enabled)

  @doc "`list_installed_plugins()`."
  def list(dir \\ default_dir()), do: Installation.list(__MODULE__, dir)

  @doc "`load_installed_plugins()`: the enabled ones, loaded."
  def load_installed(dir \\ default_dir()), do: Installation.load_installed(__MODULE__, dir)

  @doc "`get_installed_plugin(name)`."
  def get(name, dir \\ default_dir()), do: Installation.get(dir, name)

  @doc "`update_plugin(name)`."
  def update(name, dir \\ default_dir()), do: Installation.update(__MODULE__, dir, name)

  ## PluginInstallationInterface

  @doc "`load_from_dir(dir)`: `Plugin.load(dir)`, `{:ok, plugin}` or `{:invalid, message}`."
  def load_dir(dir) do
    case Plugin.load(dir) do
      {:ok, plugin} -> {:ok, plugin}
      {:error, message} -> {:invalid, message}
    end
  end

  @doc "The plugin's name, version and description."
  def info(plugin),
    do: %{"name" => plugin.name, "version" => plugin.version, "description" => plugin.description}
end
