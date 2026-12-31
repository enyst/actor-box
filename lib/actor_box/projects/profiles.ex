defmodule ActorBox.Projects.Profiles do
  @moduledoc """
  The two predefined agent profiles of Projects (`project_profiles.py`):
  `project-coordinator` and `project-worker`, made from the user's active
  agent profile the first time a project needs one, never overwritten.
  """

  require Logger

  alias ActorBox.Profiles.{AgentStore, LLMStore}
  alias ActorBox.PyJSON
  alias ActorBox.Settings.Model
  alias ActorBox.Settings.Store, as: SettingsStore

  @names %{coordinator: "project-coordinator", worker: "project-worker"}
  @coordinator_tools ~w(terminal file_editor task_tracker)
  @worker_withheld ~w(start_child_conversation)
  @max_profiles 50

  defp agents, do: AgentStore.dir(SettingsStore.default_dir())

  @doc """
  `ensure_project_profile`: the id (dashed) of `role`'s profile, created
  from the active OpenHands agent profile when missing; nil when there is
  none to build it from or the store is full.
  """
  def ensure(role, settings) do
    dir = agents()
    name = Map.fetch!(@names, role)

    created =
      AgentStore.locked(dir, fn ->
        if File.exists?(Path.join(dir, name <> ".json")) do
          {:ok, profile} = AgentStore.load(dir, name)
          {:existing, Model.get(profile, "id")}
        else
          create(role, name, dir, settings)
        end
      end)

    case created do
      {:existing, id} ->
        to_string(id)

      {:created, id} ->
        Logger.info("Created the #{name} agent profile (id=#{id})")
        id

      nil ->
        nil
    end
  end

  defp create(role, name, dir, settings) do
    active = settings && Model.get(settings, "active_agent_profile_id")
    active_name = active && AgentStore.name_for_id(dir, to_string(active))

    with name_found when is_binary(name_found) <- active_name,
         {:ok, %Model{name: "OpenHandsAgentProfile"} = base} <- AgentStore.load(dir, name_found) do
      id = ActorBox.Projects.new_profile_id()

      profile =
        base
        |> Model.put("id", id)
        |> Model.put("name", name)
        |> Model.put("revision", 0)
        |> Model.put("tools", tools(role, Model.get(base, "tools")))
        |> Model.put("llm_profile_ref", llm_profile_ref(base, settings))
        |> Model.put("persona", nil)

      case AgentStore.save(dir, profile, @max_profiles) do
        :ok ->
          {:created, id}

        {:error, :limit} ->
          Logger.warning("No room for the #{name} agent profile")
          nil
      end
    else
      _ -> nil
    end
  end

  defp tools(:coordinator, _base), do: Enum.map(@coordinator_tools, &tool/1)
  defp tools(:worker, nil), do: nil

  defp tools(:worker, base),
    do: Enum.reject(base, &(Model.get(&1, "name") in @worker_withheld))

  defp tool(name),
    do: Model.nested!("Tool", PyJSON.object(name: name, params: %ActorBox.PyJSON.Object{}), %{})

  # _llm_profile_ref: the active LLM profile when the base names one that
  # was never saved.
  defp llm_profile_ref(base, settings) do
    ref = Model.get(base, "llm_profile_ref")
    active = Model.get(settings, "active_profile")
    saved? = &File.exists?(Path.join(LLMStore.new(SettingsStore.default_dir()).dir, "#{&1}.json"))

    if active == nil or not saved?.(active) or saved?.(ref), do: ref, else: active
  end

  @doc """
  `runs_in_a_project`: whether a profile (by dashed id) can run a project's
  coordinator or worker (not an ACP agent); nil when there is none.
  """
  def runs_in_a_project(id) do
    dir = agents()

    case AgentStore.name_for_id(dir, to_string(id)) do
      nil ->
        nil

      name ->
        case AgentStore.load(dir, name) do
          {:ok, %Model{name: "ACPAgentProfile"}} -> false
          {:ok, _} -> true
          {:error, reason} -> raise ActorBox.Unhandled, message: inspect(reason)
        end
    end
  end
end
