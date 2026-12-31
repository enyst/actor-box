defmodule ActorBox.Projects.Worker do
  @moduledoc """
  `ProjectService.start_worker`: a project's new member, started by its
  coordinator through `POST /api/conversations/{id}/children` (the
  `start_child_conversation` tool).

  A worker runs the project's `worker_agent_profile_id`, or the predefined
  worker profile (`ActorBox.Projects.Profiles`), or the user's active
  agent profile; an ACP profile does not count. It keeps what makes it
  part of the project: the `project` tag (and no other), the
  coordinator's workspace (in a worktree when asked and possible), the
  parent link, the coordinator's confirmation policy, secrets and other
  stored configuration, the coordinator as sender of the task, the
  worker's prompt preset with its `<PROJECT>` block, and the tools a
  worker uses. It does not take the coordinator's agent, launch additions
  or client tools.
  """

  alias ActorBox.Conversations.{Lifecycle, Loaded, Store}
  alias ActorBox.Projects
  alias ActorBox.Projects.{Memory, Profiles, Prompts}
  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model
  alias ActorBox.Settings.Store, as: SettingsStore

  @prompt_filename "system_prompt_project_worker.j2"
  @member_tools ~w(write_artifact read_artifact list_artifacts reply_artifact_comment resolve_artifact_comment list_channels read_project_memory update_project_memory read_conversation)
  @worker_tools @member_tools ++ ["resolve_conversation"]

  # ConversationConfig.model_fields: what a worker copies from its
  # coordinator before the worker's own fields replace some.
  @config_fields ~w(workspace worktree worktree_options conversation_id parent_conversation_id confirmation_policy security_analyzer initial_message max_iterations stuck_detection secrets secrets_encrypted tool_module_qualnames client_tools agent_launch_additions agent_definitions plugins hook_config tags user_id observability_metadata observability_tags observability_span_name observability_parent_span_context autotitle title_llm_profile prompt)

  @doc "`PROJECT_WORKER_TOOLS`."
  def tools, do: @worker_tools

  @doc """
  Start a worker of the coordinator `coordinator` (its loaded entry:
  stored record and state, dashed id `coordinator_id`) for `project`
  (the member's project, its JSON object), from `request` (a
  `StartChildConversationRequest`). The route's answer.
  """
  def start(project, coordinator_id, %{stored: stored} = entry, %Model{} = request) do
    cond do
      Object.get(project, "coordinator_conversation_id") != hex(coordinator_id) ->
        detail(409, "Only the project's coordinator starts conversations in a project")

      true ->
        case worker_profile(project, stored) do
          nil ->
            detail(
              422,
              "No agent profile to start a worker from: set the project's worker profile, or an active agent profile the server can run"
            )

          profile_id ->
            # The title is checked before anything starts: Python saves it
            # after the launch, so a refused title leaves a running worker
            # behind that a retry would double.
            with :ok <- check_title(Model.get(request, "title")) do
              launch(project, coordinator_id, entry, request, profile_id)
            end
        end
    end
  end

  defp launch(project, coordinator_id, %{stored: stored, state: state}, request, profile_id) do
    worker_id = Projects.new_coordinator_id()
    title = Model.get(request, "title")
    stored_dump = Model.dump(stored, :plaintext)

    config =
      Enum.reduce(@config_fields, %Object{}, fn name, acc ->
        if Object.has_key?(stored_dump, name),
          do: Object.put(acc, name, Object.get(stored_dump, name)),
          else: acc
      end)

    body =
      config
      |> Object.put("conversation_id", worker_id)
      |> Object.put("parent_conversation_id", coordinator_id)
      |> Object.put("worktree", Model.get(request, "isolation") == "worktree")
      |> Object.put("worktree_options", nil)
      |> Object.put("secrets_encrypted", false)
      |> Object.put("client_tools", [])
      |> Object.put("agent_launch_additions", nil)
      |> Object.put(
        "initial_message",
        PyJSON.object(
          role: "user",
          content: [PyJSON.object(type: "text", text: Model.get(request, "task"))],
          sender_conversation_id: coordinator_id
        )
      )
      |> Object.put("tags", PyJSON.object(project: Object.get(project, "id")))
      |> Object.put("autotitle", title == nil)
      |> Object.put("prompt", nil)
      |> Object.put("agent_profile_id", profile_id)
      |> Object.put("max_budget_per_run", Model.get(state, "max_budget_per_run"))

    role = %{
      prompt_filename: @prompt_filename,
      context: context(project, {Model.get(stored, "title"), coordinator_id, :coordinator}),
      tools: Enum.map(@worker_tools, &{&1, %Object{}})
    }

    case Lifecycle.start_in_project(body, role) do
      {:json, 201, info} ->
        with :ok <- titled(worker_id, title) do
          answer(info, title, stored, coordinator_id, worker_id)
        end

      {:launch_failure, response} ->
        detail(
          422,
          "Cannot start the conversation from agent profile #{profile_id}: #{launch_detail(response)}"
        )

      other ->
        other
    end
  end

  # StartChildConversationResponse.
  defp answer(info, title, stored, coordinator_id, worker_id) do
    workspace = Object.get(Object.get(info, "workspace"), "working_dir")
    coordinator_dir = stored |> Model.get("workspace") |> Model.get("working_dir")
    shared = resolved(workspace) == resolved(to_string(coordinator_dir))

    {:json, 201,
     PyJSON.object(
       conversation_id: worker_id,
       parent_conversation_id: coordinator_id,
       status: Object.get(info, "execution_status"),
       title: if(title != nil, do: title, else: Object.get(info, "title")),
       url: nil,
       workspace: workspace,
       isolation: if(shared, do: "shared", else: "worktree")
     )}
  end

  # Path.resolve(): the absolute path with every link followed.
  defp resolved(path), do: path |> Path.expand() |> ActorBox.Static.realpath()

  # UpdateConversationRequest(title=...), as `_titled` builds it: the
  # refusal is str(ValidationError), Python's 422 detail.
  defp check_title(nil), do: :ok

  defp check_title(title) do
    case Model.validate("UpdateConversationRequest", PyJSON.object(title: title)) do
      {:ok, _} ->
        :ok

      {:error, {:validation, errors}} ->
        detail(422, ActorBox.PyErrors.validation_error("UpdateConversationRequest", errors))

      {:error, {:exception, _type, message}} ->
        detail(422, message)
    end
  end

  defp titled(_id, nil), do: :ok

  defp titled(id, title) do
    case Lifecycle.update(id, PyJSON.object(title: title)) do
      {:json, 200, _} -> :ok
      other -> other
    end
  end

  # _worker_profile: the project's worker profile (when it can run in a
  # project), else the predefined one, else the active one; nil for a
  # workspace a normal start cannot take.
  defp worker_profile(project, stored) do
    workspace = Model.get(stored, "workspace")

    if not match?(%Model{name: "LocalWorkspace"}, workspace) do
      nil
    else
      settings = settings()

      case Object.get(project, "worker_agent_profile_id") do
        nil ->
          # The predefined profile counts only when it can run in a project
          # (one renamed from an ACP profile cannot); else the active one.
          project_profile(Profiles.ensure(:worker, settings)) ||
            project_profile(settings && Model.get(settings, "active_agent_profile_id"))

        id ->
          project_profile(id)
      end
    end
  end

  defp project_profile(nil), do: nil
  defp project_profile(""), do: nil

  # Projects keep ids as hex; profiles are named by the dashed form.
  defp project_profile(id) do
    id = id |> to_string() |> String.replace("-", "") |> String.downcase() |> Store.dashed()
    if Profiles.runs_in_a_project(id) == true, do: id, else: nil
  end

  defp context(project, starter) do
    memory =
      try do
        case Memory.get(Object.get(project, "id"), Memory.index()) do
          %{content: content} -> content
          nil -> nil
        end
      rescue
        _ in [File.Error, ArgumentError] -> nil
      end

    Prompts.worker_context(
      Object.get(project, "name"),
      Object.get(project, "description"),
      starter,
      memory
    )
  end

  defp launch_detail({:json, _status, %Object{} = body}) do
    case Object.get(body, "detail") do
      text when is_binary(text) ->
        text

      %Object{} = detail ->
        case Object.get(detail, "message") do
          message when is_binary(message) -> message
          _ -> PyJSON.encode!(detail)
        end

      other ->
        PyJSON.encode!(other)
    end
  end

  defp launch_detail({:json, _status, %{detail: text}}), do: to_string(text)
  defp launch_detail({:server_error, _status, text}), do: text
  defp launch_detail(other), do: inspect(other)

  defp settings do
    {_dir, cipher, _catalog} = ActorBox.Conversations.API.catalog()

    case SettingsStore.load(SettingsStore.new(SettingsStore.default_dir(), cipher)) do
      {:ok, settings} -> settings
      _ -> nil
    end
  end

  defp hex(id), do: id |> to_string() |> String.replace("-", "") |> String.downcase()

  defp detail(status, text), do: {:json, status, PyJSON.object(detail: text)}

  @doc """
  The route, `start_child_conversation`: a parent that is a member of an
  existing project (Projects on) starts a worker; any other parent's
  ordinary child is not ported (501). An unknown parent is 404.
  """
  def children(raw_id, body) do
    path = ActorBox.Conversations.API.uuid(raw_id, ["path", "conversation_id"])
    request = ActorBox.Requests.body("StartChildConversationRequest", body)

    case {path, request} do
      {_, {:error, response}} ->
        response

      {{:ok, hex}, {:ok, request}} ->
        parent(hex, request)

      {path, request} ->
        path_errors = with {:error, errors} <- path, do: errors
        body_errors = with {:errors, errors} <- request, do: errors

        ActorBox.Requests.unprocessable(
          List.wrap(if is_list(path_errors), do: path_errors, else: []) ++
            List.wrap(if is_list(body_errors), do: body_errors, else: [])
        )
    end
  end

  # _get_or_load_event_service. A loaded parent is read without its state
  # lock: the caller is usually the coordinator's own tool call, whose
  # step holds it.
  defp parent(hex, request) do
    not_found = detail(404, "Parent conversation not found")

    woken =
      case Loaded.get(Store.dir(), hex) do
        %{stored: _} = entry ->
          {:woken, entry}

        nil ->
          Lifecycle.with_woken(hex, fn _dir, _cipher, entry -> {:woken, entry} end, not_found)
      end

    case woken do
      {:woken, entry} ->
        tags =
          case Model.get(entry.stored, "tags") do
            %Model{} = tags -> Model.dump(tags, :plaintext)
            %Object{} = tags -> tags
            _ -> %Object{}
          end

        case Projects.member_of(tags) do
          nil ->
            detail(501, "Not implemented in actor-box yet: child conversations outside a project")

          project ->
            start(project, Store.dashed(hex), entry, request)
        end

      response ->
        response
    end
  end
end
