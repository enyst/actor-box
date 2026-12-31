defmodule ActorBox.Projects.Coordinator do
  @moduledoc """
  `ProjectService.start_coordinator`: the coordinator conversation the
  server starts with a new project. It runs the given agent profile, or
  the predefined coordinator profile (`ActorBox.Projects.Profiles`), or the
  user's active one, with the coordinator's prompt preset, its `<PROJECT>`
  block and the project tools added at launch, and joins the project
  through its `project` tag. With a first note (sender `system`) it runs
  on it at once.
  """

  alias ActorBox.Conversations.{Lifecycle, Run}
  alias ActorBox.Projects.{Memory, Profiles, Prompts}
  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model
  alias ActorBox.Settings.Store, as: SettingsStore

  @prompt_filename "system_prompt_project_coordinator.j2"
  @member_tools ~w(write_artifact read_artifact list_artifacts reply_artifact_comment resolve_artifact_comment list_channels read_project_memory update_project_memory read_conversation)
  @coordinator_tools ~w(list_workers message_worker read_worker start_child_conversation find_conversations) ++
                       @member_tools
  @system_sender "system"

  @doc "`PROJECT_COORDINATOR_TOOLS`."
  def tools, do: @coordinator_tools

  @doc """
  Start the coordinator of `project` (its JSON object) in `working_dir`.
  `options` are the `StartConversationRequest` fields the client passed
  on (`NewProjectCoordinator.start_options`, plain JSON). `{:ok, info}`
  (the started conversation's JSON), `{:value_error, message}` (the
  route's 422) or `{:error, response}`.
  """
  def start(project, working_dir, profile_id, title, %Object{} = options, first_note) do
    hex = Object.get(project, "id")
    settings = settings()

    profile_id =
      profile_id || Profiles.ensure(:coordinator, settings) ||
        (settings && present(Model.get(settings, "active_agent_profile_id")))

    cond do
      profile_id == nil ->
        {:value_error,
         "No agent profile to start the coordinator from: pass agent_profile_id or set an active agent profile"}

      Profiles.runs_in_a_project(profile_id) == false ->
        {:value_error,
         "Agent profile #{profile_id} cannot coordinate a project: an ACP agent takes neither the coordinator's prompt nor its tools"}

      true ->
        launch(project, hex, working_dir, to_string(profile_id), title, options, first_note)
    end
  end

  defp present(nil), do: nil
  defp present(""), do: nil
  defp present(id), do: to_string(id)

  defp launch(project, hex, working_dir, profile_id, title, options, first_note) do
    tags = Object.put(Object.get(options, "tags") || %Object{}, "project", hex)
    # The server picks the coordinator's id, so its prompt can name it.
    id = ActorBox.Projects.new_coordinator_id()

    body =
      options
      |> Object.delete("tags")
      |> Object.put("conversation_id", id)
      |> Object.put("workspace", PyJSON.object(working_dir: working_dir))
      |> Object.put("agent_profile_id", profile_id)
      |> Object.put("tags", tags)
      |> Object.put("autotitle", title == nil)

    role = %{
      prompt_filename: @prompt_filename,
      context: context(project, id),
      tools: role_tools()
    }

    case Lifecycle.start_in_project(body, role) do
      {:json, 201, info} ->
        with :ok <- titled(id, title),
             :ok <- send_note(id, first_note) do
          {:ok, info}
        else
          error ->
            # Nothing this request made outlives it: the caller drops the
            # record and its folder, this the conversation.
            Lifecycle.delete(id)
            error
        end

      {:launch_failure, response} ->
        {:value_error,
         "Cannot start the coordinator from agent profile #{profile_id}: #{detail(response)}"}

      other ->
        {:error, other}
    end
  end

  defp role_tools do
    tools = Enum.map(@coordinator_tools, &{&1, %Object{}})

    # Its ask_user passes on the members' questions too.
    if ActorBox.Settings.Experimental.enabled_now?("ask_user"),
      do: tools ++ [{"ask_user", PyJSON.object(for_conversations: true)}],
      else: tools
  end

  # _project_prompt for the coordinator: nil when the project memory
  # cannot be read leaves the memory out.
  defp context(project, id) do
    memory =
      try do
        case Memory.get(Object.get(project, "id"), Memory.index()) do
          %{content: content} -> content
          nil -> nil
        end
      rescue
        _ in [File.Error, ArgumentError] -> nil
      end

    Prompts.coordinator_context(
      Object.get(project, "name"),
      Object.get(project, "description"),
      id,
      memory
    )
  end

  defp titled(_id, nil), do: :ok

  defp titled(id, title) do
    case Lifecycle.update(id, PyJSON.object(title: title)) do
      {:json, 200, _} -> :ok
      other -> {:error, other}
    end
  end

  # The note sent and run; a failure is the caller's to roll back, as
  # Python's send_message raising out of start_coordinator.
  defp send_note(_id, nil), do: :ok

  defp send_note(id, text) do
    hex = String.replace(id, "-", "")
    message = PyJSON.object(role: "user", content: [PyJSON.object(type: "text", text: text)])
    {:ok, message} = Run.message(message)

    Lifecycle.with_woken(hex, fn dir, cipher, entry ->
      with {:ok, _entry} <-
             Run.deliver(dir, hex, cipher, entry, message, nil, nil, @system_sender) do
        Run.start(dir, hex)
        :ok
      end
    end)
    |> case do
      :ok -> :ok
      {:error, response} -> {:error, response}
      response -> {:error, response}
    end
  end

  # str(exc) of the LaunchFailure: a structured detail's `message`.
  defp detail({:json, _status, body}) do
    case body do
      %{detail: text} -> to_text(text)
      %Object{} -> to_text(Object.get(body, "detail"))
      _ -> to_text(body)
    end
  end

  defp detail({:server_error, _status, text}), do: text
  defp detail(other), do: inspect(other)

  defp to_text(text) when is_binary(text), do: text

  defp to_text(%Object{} = detail) do
    case Object.get(detail, "message") do
      message when is_binary(message) -> message
      _ -> PyJSON.encode!(detail)
    end
  end

  defp to_text(value), do: PyJSON.encode!(value)

  defp settings do
    {_dir, cipher, _catalog} = ActorBox.Conversations.API.catalog()

    case SettingsStore.load(SettingsStore.new(SettingsStore.default_dir(), cipher)) do
      {:ok, settings} -> settings
      _ -> nil
    end
  end
end
