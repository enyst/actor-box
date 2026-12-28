defmodule ActorBox.Skills.API do
  @moduledoc """
  The routes of `skills_router.py` at `/api/skills`: load the merged skills
  (`POST /api/skills`), the profile catalog (`GET /catalog`), refresh the
  public extensions clone (`POST /sync`), and the installed skills
  (`POST /install`, `GET /installed`, `GET`/`PATCH`/`DELETE
  /installed/{skill_name}`, `POST /installed/{skill_name}/refresh`), and the
  marketplace catalog (`GET /marketplace`).

  Not ported yet: loading registered marketplaces' skills, and the
  marketplace catalog while the public catalog is enabled; both answer 501.

  Answers are `{:json, status, body}`, or `{:unhandled, message}` for an
  exception Python does not catch.
  """

  alias ActorBox.{Body, Config, PyJSON, Requests}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model
  alias ActorBox.Skills.{GitCache, Installed, Loader, Skill}

  @name_pattern "^[a-z0-9]+(-[a-z0-9]+)*$"

  ## POST /api/skills

  @doc "`get_skills(request)`."
  def load(body) do
    with {:ok, request} <- validate("SkillsRequest", body) do
      get = fn key, default -> field(request, key, default) end

      urls =
        for url <- field(get.("sandbox_config", nil) || %{}, "exposed_urls", []) || [] do
          %{name: field(url, "name"), url: field(url, "url"), port: field(url, "port")}
        end

      orgs =
        for org <- get.("org_configs", nil) || [],
            do: {field(org, "org_repo_url"), field(org, "org_name")}

      registrations =
        merge_registrations(server_registrations(), get.("registered_marketplaces", []) || [])

      result =
        Loader.load_all_skills(
          load_public: get.("load_public", true),
          load_user: get.("load_user", true),
          load_project: get.("load_project", true),
          load_org: get.("load_org", true),
          project_dir: get.("project_dir", nil),
          org_repos: orgs,
          sandbox_exposed_urls: urls,
          marketplace_path: get.("marketplace_path", Loader.default_marketplace()),
          auto_load_marketplaces: Enum.count(registrations, &auto_load?/1),
          load_registered_marketplaces: get.("load_registered_marketplaces", nil)
        )

      case result do
        {:ok, %{skills: skills, sources: sources}} ->
          {:json, 200, PyJSON.object(skills: Enum.map(skills, &skill_info/1), sources: sources)}

        {:error, message} ->
          {:json, 501, %{detail: message}}
      end
    end
  end

  defp server_registrations, do: Config.current().extra["registered_marketplaces"] || []

  # _merge_registered_marketplaces: the request's replace the server's by name.
  defp merge_registrations(server, request) do
    Enum.reduce(server ++ request, [], fn reg, acc ->
      List.keystore(acc, field(reg, "name"), 0, {field(reg, "name"), reg})
    end)
    |> Enum.map(&elem(&1, 1))
  end

  defp auto_load?(reg) do
    case field(reg, "auto_load", false) do
      true -> true
      [_ | _] -> true
      _ -> false
    end
  end

  @doc "`Skill.to_skill_info()`, dumped."
  def skill_info(skill) do
    paths =
      case Model.get(skill, "trigger") do
        %Model{name: "PathTrigger"} = t -> Model.get(t, "paths")
        _ -> []
      end

    PyJSON.object(
      name: Model.get(skill, "name"),
      type: Skill.skill_type(skill),
      content: Model.get(skill, "content"),
      triggers: Skill.triggers(skill),
      paths: paths,
      source: Model.get(skill, "source"),
      description: Model.get(skill, "description"),
      is_agentskills_format: Model.get(skill, "is_agentskills_format") || false,
      disable_model_invocation: Model.get(skill, "disable_model_invocation") || false
    )
  end

  ## GET /api/skills/catalog

  @doc "`get_skill_catalog()`."
  def catalog do
    public = Loader.discover_public_skill_names()

    skills =
      for skill <- Loader.discover_profile_skills() do
        origin = if MapSet.member?(public, Model.get(skill, "name")), do: "public", else: "user"
        %Object{pairs: pairs} = skill_info(skill)
        %Object{pairs: pairs ++ [{"origin", origin}]}
      end

    {:json, 200, PyJSON.object(skills: skills)}
  end

  ## POST /api/skills/sync

  @doc "`sync_skills()`."
  def sync do
    if Loader.public_skills_enabled?() or Loader.public_catalog_enabled?() do
      repo = Path.join(Loader.skills_cache_dir(), "public-skills")

      {status, message} =
        case GitCache.clone_or_update(Loader.public_repo(), repo, Loader.public_ref(),
               strict: true
             ) do
          nil ->
            {"error", "Failed to sync skills repository"}

          _ ->
            Loader.clear_public_cache()
            {"success", "Skills repository synced successfully"}
        end

      {:json, 200, PyJSON.object(status: status, message: message)}
    else
      {:json, 200,
       PyJSON.object(
         status: "error",
         message: "Public extensions are disabled by instance policy"
       )}
    end
  end

  ## Installed skills

  @doc "`install_skill_endpoint(request)`."
  def install(body) do
    with {:ok, request} <- validate("InstallSkillRequest", body) do
      result =
        Installed.install(
          field(request, "source"),
          field(request, "ref"),
          field(request, "repo_path"),
          field(request, "force", false) == true
        )

      case result do
        {:ok, info} ->
          {:json, 200, Installed.response(info)}

        {:exists, _} ->
          {:json, 409, %{detail: "Skill already installed. Use force=true to overwrite."}}

        {:fetch_error, _} ->
          {:json, 400, %{detail: "Failed to fetch skill source. Check that the source is valid."}}

        {:invalid, _} ->
          {:json, 422, %{detail: "Invalid skill. Ensure the source contains a valid SKILL.md."}}

        other ->
          unexpected(other)
      end
    end
  end

  @doc "`list_installed_skills_endpoint()`."
  def list_installed,
    do: {:json, 200, PyJSON.object(skills: Enum.map(Installed.list(), &Installed.response/1))}

  @doc "`get_installed_skill_endpoint(skill_name)`."
  def get_installed(name) do
    with :ok <- check_name(name) do
      case Installed.get(name) do
        nil -> not_installed(name)
        info -> {:json, 200, Installed.response(info)}
      end
    end
  end

  @doc "`set_skill_enabled_endpoint(skill_name, request)`."
  def set_enabled(name, body) do
    with [] <- path_errors(name),
         {:ok, request} <- validate("UpdateSkillStateRequest", body) do
      enabled = field(request, "enabled")

      if Installed.set_enabled(name, enabled),
        do: {:json, 200, PyJSON.object(name: name, enabled: enabled)},
        else: not_installed(name)
    else
      errors when is_list(errors) -> path_and_body_errors(errors, body)
      response -> response
    end
  end

  @doc "`uninstall_skill_endpoint(skill_name)`."
  def uninstall(name) do
    with :ok <- check_name(name) do
      if Installed.uninstall(name),
        do: {:json, 200, PyJSON.object(message: "Skill '#{name}' uninstalled")},
        else: not_installed(name)
    end
  end

  @doc "`refresh_skill_endpoint(skill_name)`."
  def refresh(name) do
    with :ok <- check_name(name) do
      case Installed.update(name) do
        nil ->
          not_installed(name)

        {:ok, info} ->
          {:json, 200,
           PyJSON.object(message: "Skill '#{name}' updated", skill: Installed.response(info))}

        {:fetch_error, _} ->
          {:json, 400,
           %{
             detail: "Failed to fetch the source of skill '#{name}'. The installed copy was kept."
           }}

        {:invalid, _} ->
          {:json, 422,
           %{
             detail:
               "The source of skill '#{name}' no longer holds a valid skill. The installed copy was kept."
           }}

        other ->
          unexpected(other)
      end
    end
  end

  ## GET /api/skills/marketplace

  @doc "`get_marketplace_catalog()`."
  def marketplace do
    if Loader.public_catalog_enabled?() do
      {:json, 501,
       %{detail: "Not implemented in actor-box yet: the public skills marketplace catalog"}}
    else
      {:json, 200, PyJSON.object(disabled: true, skills: [])}
    end
  end

  ## Helpers

  defp unexpected({:not_implemented, what}),
    do: {:json, 501, %{detail: "Not implemented in actor-box yet: #{what}"}}

  # A ValueError no route catches.
  defp unexpected({:invalid_name, message}), do: {:unhandled, message}

  defp not_installed(name), do: {:json, 404, %{detail: "Skill '#{name}' is not installed"}}

  defp path_errors(name), do: Requests.path_string("skill_name", name, 255, @name_pattern)

  defp check_name(name) do
    case path_errors(name) do
      [] -> :ok
      errors -> Requests.unprocessable(errors)
    end
  end

  # FastAPI reports the path's errors and the body's together.
  defp path_and_body_errors(errors, body) do
    body_errors =
      case Body.validate("UpdateSkillStateRequest", body) do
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
