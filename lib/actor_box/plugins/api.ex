defmodule ActorBox.Plugins.API do
  @moduledoc """
  The routes of `plugins_router.py` at `/api/plugins`: the locally
  available plugins (`POST /api/plugins`), the installed plugins
  (`POST /install`, `GET /installed`, `GET`/`PATCH`/`DELETE
  /installed/{plugin_name}`, `POST /installed/{plugin_name}/refresh`) and
  the plugins marketplace catalog (`GET /marketplace`).

  Not ported yet: `POST /fetch` (the strict fetch, which the UI does not
  call), which answers 501.

  Answers are `{:json, status, body}`, or `{:unhandled, message}` for an
  exception Python does not catch.
  """

  alias ActorBox.{Body, Requests}
  alias ActorBox.Extensions.Installation
  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Plugins.{Discovery, Installed, Plugin}
  alias ActorBox.Skills.Loader

  @name_pattern "^[a-z0-9]+(?:-[a-z0-9]+)*$"

  ## POST /api/plugins

  @doc "`get_plugins(request)`."
  def load(body) do
    with {:ok, request} <- validate("PluginsRequest", body) do
      plugins =
        Discovery.load_available(field(request, "project_dir"),
          include_user: field(request, "load_user", true),
          include_project: field(request, "load_project", true)
        )

      {:json, 200, PyJSON.object(plugins: Enum.map(plugins, &plugin_info/1))}
    end
  end

  # _plugin_info(plugin)
  defp plugin_info(plugin) do
    PyJSON.object(
      name: plugin.name,
      version: plugin.version,
      description: plugin.description,
      path: plugin.path,
      skills: Plugin.skill_summaries(plugin),
      files: Plugin.files(plugin.path)
    )
  end

  ## Installed plugins

  @doc "`install_plugin_endpoint(request)`."
  def install(body) do
    with {:ok, request} <- validate("InstallPluginRequest", body) do
      result =
        Installed.install(
          field(request, "source"),
          field(request, "ref"),
          field(request, "repo_path"),
          field(request, "force", false) == true
        )

      case result do
        {:ok, info} ->
          {:json, 200, installed_response(info)}

        {:exists, _} ->
          {:json, 409, %{detail: "Plugin already installed. Use force=true to overwrite."}}

        {:fetch_error, _} ->
          {:json, 400,
           %{detail: "Failed to fetch plugin source. Check that the source is valid."}}

        {invalid, _} when invalid in [:invalid, :invalid_name] ->
          {:json, 422, %{detail: "Invalid plugin. Ensure it has a valid kebab-case name."}}
      end
    end
  end

  @doc "`list_installed_plugins_endpoint()`."
  def list_installed,
    do: {:json, 200, PyJSON.object(plugins: Enum.map(Installed.list(), &installed_response/1))}

  @doc "`get_installed_plugin_endpoint(plugin_name)`."
  def get_installed(name) do
    with :ok <- check_name(name) do
      case Installed.get(name) do
        nil -> not_installed(name)
        info -> {:json, 200, installed_response(info)}
      end
    end
  end

  @doc "`set_plugin_enabled_endpoint(plugin_name, request)`."
  def set_enabled(name, body) do
    with [] <- path_errors(name),
         {:ok, request} <- validate("UpdatePluginStateRequest", body) do
      enabled = field(request, "enabled")

      if Installed.set_enabled(name, enabled),
        do: {:json, 200, PyJSON.object(name: name, enabled: enabled)},
        else: not_installed(name)
    else
      errors when is_list(errors) -> path_and_body_errors(errors, body)
      response -> response
    end
  end

  @doc "`uninstall_plugin_endpoint(plugin_name)`."
  def uninstall(name) do
    with :ok <- check_name(name) do
      if Installed.uninstall(name),
        do: {:json, 200, PyJSON.object(message: "Plugin '#{name}' uninstalled")},
        else: not_installed(name)
    end
  end

  @doc "`refresh_plugin_endpoint(plugin_name)`."
  def refresh(name) do
    with :ok <- check_name(name) do
      case Installed.update(name) do
        nil ->
          not_installed(name)

        {:ok, info} ->
          {:json, 200,
           PyJSON.object(message: "Plugin '#{name}' updated", plugin: installed_response(info))}

        {:fetch_error, _} ->
          {:json, 400,
           %{
             detail:
               "Failed to fetch the source of plugin '#{name}'. The installed copy was kept."
           }}

        {invalid, _} when invalid in [:invalid, :invalid_name] ->
          {:json, 422,
           %{
             detail:
               "The source of plugin '#{name}' no longer holds a valid plugin. The installed copy was kept."
           }}
      end
    end
  end

  # _installed_response(info): the plugin's skills and files, null when it
  # does not load.
  defp installed_response(info) do
    {skills, files} =
      case Plugin.load(info["install_path"]) do
        {:ok, plugin} -> {Plugin.skill_summaries(plugin), Plugin.files(plugin.path)}
        {:error, _} -> {nil, nil}
      end

    %Object{pairs: pairs} = Installation.response(info)
    %Object{pairs: pairs ++ [{"skills", skills}, {"files", files}]}
  end

  ## GET /api/plugins/marketplace

  @doc "`get_marketplace_catalog()`."
  def marketplace do
    case ActorBox.Marketplace.Catalogs.plugins() do
      {:ok, plugins} ->
        {:json, 200,
         PyJSON.object(disabled: not Loader.public_catalog_enabled?(), plugins: plugins)}

      unhandled ->
        unhandled
    end
  end

  ## Helpers

  defp not_installed(name), do: {:json, 404, %{detail: "Plugin '#{name}' is not installed"}}

  defp path_errors(name), do: Requests.path_string("plugin_name", name, 255, @name_pattern)

  defp check_name(name) do
    case path_errors(name) do
      [] -> :ok
      errors -> Requests.unprocessable(errors)
    end
  end

  # FastAPI reports the path's errors and the body's together.
  defp path_and_body_errors(errors, body) do
    body_errors =
      case Body.validate("UpdatePluginStateRequest", body) do
        {:error, 422, out} -> Object.get(out, "detail")
        _ -> []
      end

    Requests.unprocessable(errors ++ body_errors)
  end

  defp validate(name, body) do
    case Body.validate(name, body) do
      {:ok, value} -> {:ok, value}
      {:error, status, out} -> {:json, status, out}
    end
  end

  defp field(object, key, default \\ nil)
  defp field(%Object{} = o, key, default), do: Object.get(o, key, default)
  defp field(%{} = m, key, default), do: Map.get(m, key, default)
  defp field(_, _key, default), do: default
end
