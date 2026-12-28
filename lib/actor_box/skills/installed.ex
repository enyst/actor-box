defmodule ActorBox.Skills.Installed do
  @moduledoc """
  The SDK's installed skills (`openhands.sdk.skills.installed`): skills
  copied into `<persistence>/skills/installed/<name>`, managed by the
  generic `ActorBox.Extensions.Installation` with this module as the
  `SkillInstallationInterface`.
  """

  alias ActorBox.Extensions.Installation
  alias ActorBox.Settings.Model
  alias ActorBox.Skills.{Loader, Paths, Skill}

  @doc "`DEFAULT_INSTALLED_SKILLS_DIR`: `<persistence>/skills/installed`, resolved."
  def default_dir, do: Paths.resolve(Path.join([Paths.persistence_dir(), "skills", "installed"]))

  @doc "`InstalledSkillResponse.from_skill_info(info)`."
  defdelegate response(info), to: Installation

  @doc "`install_skill(source, ref, repo_path, force)`: see `Installation.install/7`."
  def install(source, ref, repo_path, force, dir \\ default_dir()),
    do: Installation.install(__MODULE__, dir, source, ref, repo_path, force)

  @doc "`uninstall_skill(name)`."
  def uninstall(name, dir \\ default_dir()), do: Installation.uninstall(dir, name)

  @doc "`enable_skill(name)` / `disable_skill(name)`."
  def set_enabled(name, enabled, dir \\ default_dir()),
    do: Installation.set_enabled(__MODULE__, dir, name, enabled)

  @doc "`list_installed_skills()`."
  def list(dir \\ default_dir()), do: Installation.list(__MODULE__, dir)

  @doc "`get_installed_skill(name)`."
  def get(name, dir \\ default_dir()), do: Installation.get(dir, name)

  @doc "`update_skill(name)`."
  def update(name, dir \\ default_dir()), do: Installation.update(__MODULE__, dir, name)

  ## SkillInstallationInterface

  @doc "`load_from_dir(dir)`: `{:ok, skill}` or `{:invalid, message}`."
  def load_dir(dir) do
    case Loader.find_skill_md(dir) do
      nil ->
        {:invalid, "Skill directory is missing SKILL.md: #{dir}"}

      md ->
        case Skill.load(md, strict: true) do
          {:ok, skill} -> {:ok, skill}
          {:error, message} -> {:invalid, message}
        end
    end
  end

  @doc "The skill's name, version and description."
  def info(skill) do
    %{
      "name" => Model.get(skill, "name"),
      "version" => Model.get(skill, "version") || "1.0.0",
      "description" => Model.get(skill, "description")
    }
  end
end
