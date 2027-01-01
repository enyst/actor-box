defmodule ActorBox.Projects.API do
  @moduledoc """
  The Python server's `projects_router.py`, records and board: `GET
  /api/projects` and `/summaries`, `POST` (with its coordinator,
  `ActorBox.Projects.Coordinator`), `GET`,
  `PATCH` and `DELETE /api/projects/{id}`, `POST .../archive`, the board
  (`GET .../conversations`), `GET .../usage`, and a member's removal,
  resolve and reopen. Every route answers 404 "Projects are turned off"
  while the feature is off.

  Memory and the transcript route are in `ActorBox.Projects.MemoryAPI`,
  artifacts and comments in `ActorBox.Projects.ArtifactsAPI`, channels in
  `ActorBox.Projects.ChannelsAPI`.
  """

  require Logger

  alias ActorBox.{Config, Inbox, Projects, PyDatetime, PyJSON, Requests}
  alias ActorBox.Conversations.{API, Lifecycle}
  alias ActorBox.Profiles.AgentStore
  alias ActorBox.Projects.{Coordinator, Prompts, Store}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.{Model, Validators}

  @corrupted "Projects file is corrupted"
  @attention_order %{
    "needs_you" => 0,
    "asking" => 1,
    "working" => 2,
    "idle" => 3,
    "resolved" => 4
  }

  defp dir, do: Store.default_dir()

  ## The feature gate and the file

  @doc false
  def require_on do
    if Projects.enabled?(),
      do: :ok,
      else: {:json, 404, PyJSON.object(detail: "Projects are turned off")}
  end

  # _load: a missing file is no projects, one that does not load is a 409.
  @doc false
  def load do
    case Store.load(dir()) do
      {:ok, nil} ->
        if Store.exists?(dir()),
          do: {:json, 409, PyJSON.object(detail: @corrupted)},
          else: {:ok, []}

      {:ok, projects} ->
        {:ok, projects}

      {:error, _} ->
        Logger.error("Projects read failed - file I/O error")
        {:server_error, 500, "Failed to read projects"}
    end
  end

  # _update: `fun` returns the new list, or `{:refuse, response}`.
  defp update(fun) do
    case Store.update(dir(), fun) do
      {:ok, projects} ->
        {:ok, projects}

      {:refuse, response} ->
        response

      {:error, :refused} ->
        Logger.error("Projects update blocked: projects file is corrupted")
        {:json, 409, PyJSON.object(detail: @corrupted)}

      {:error, _} ->
        Logger.error("Projects update failed - file I/O error")
        {:server_error, 500, "Failed to save projects"}
    end
  end

  @doc false
  def find(projects, hex) do
    case Enum.find(projects, &(Object.get(&1, "id") == hex)) do
      nil -> {:json, 404, PyJSON.object(detail: "Project not found")}
      project -> {:ok, project}
    end
  end

  @doc false
  def find_open(projects, hex) do
    with {:ok, project} <- find(projects, hex) do
      if Object.get(project, "archived_at") == nil,
        do: {:ok, project},
        else: {:json, 409, PyJSON.object(detail: "Project is archived")}
    end
  end

  # _replace_project: the change with a new `updated_at`.
  defp replace(projects, hex, changes) do
    Enum.map(projects, fn project ->
      if Object.get(project, "id") == hex,
        do:
          Enum.reduce([{"updated_at", now()} | changes] |> Enum.reverse(), project, fn {k, v},
                                                                                       acc ->
            Object.put(acc, k, v)
          end),
        else: project
    end)
  end

  defp now, do: ActorBox.Wire.now_iso()

  @doc false
  def path_uuid(raw, name), do: API.uuid(raw, ["path", name])

  @doc false
  def paths(pairs) do
    case API.collect(pairs) do
      {:ok, values} -> {:ok, values}
      {:error, response} -> response
    end
  end

  ## GET /api/projects

  @doc "`list_projects`: oldest first."
  def list do
    with :ok <- require_on(), {:ok, projects} <- load() do
      {:json, 200, PyJSON.object(projects: projects)}
    end
  end

  ## GET /api/projects/summaries

  @doc "`list_project_summaries`."
  def summaries do
    with :ok <- require_on(), {:ok, projects} <- load() do
      members =
        Enum.group_by(tagged(nil), fn {_stored, _status, tags} -> Object.get(tags, "project") end)

      summaries =
        Enum.map(projects, fn project ->
          rows = Enum.map(Map.get(members, Object.get(project, "id"), []), &conversation/1)

          PyJSON.object(
            project_id: Object.get(project, "id"),
            needs_you:
              Enum.count(rows, &(Object.get(&1, "attention") in ["needs_you", "asking"])),
            working: Enum.count(rows, &(Object.get(&1, "attention") == "working")),
            last_active_at:
              Enum.max_by(
                [
                  Object.get(project, "updated_at")
                  | Enum.map(rows, &Object.get(&1, "updated_at"))
                ],
                &PyDatetime.sort_key/1
              )
          )
        end)

      {:json, 200, PyJSON.object(summaries: summaries)}
    end
  end

  ## POST /api/projects

  @doc "`create_project`."
  def create(body) do
    with :ok <- require_on(),
         {:ok, request} <- validate("CreateProjectRequest", body) do
      coordinator = Model.get(request, "coordinator")
      worker = Model.get(request, "worker_agent_profile_id")

      coordinator_profile = coordinator && Model.get(coordinator, "agent_profile_id")

      with nil <- coordinator_profile && profile_error(coordinator_profile),
           {:ok, note} <- source_note(coordinator) do
        # The id is drawn before the worker profile is checked, as Python
        # makes the ProjectItem first.
        id = Projects.new_id()

        case create_new(request, worker, id) do
          {:json, 201, project} when coordinator != nil ->
            start_new_coordinator(project, coordinator, note)

          other ->
            other
        end
      end
    end
  end

  # _source_conversation_note: the conversation exists and is in no open
  # project.
  defp source_note(nil), do: {:ok, nil}

  defp source_note(coordinator) do
    case Model.get(coordinator, "source_conversation_id") do
      nil ->
        {:ok, nil}

      id ->
        id = to_string(id)
        {_dir, _cipher, catalog} = API.cataloged()

        case catalog.records[String.replace(id, "-", "")] do
          nil ->
            {:json, 404, PyJSON.object(detail: "Conversation #{id} not found")}

          record ->
            stored = record.stored
            project = Projects.member_of(Model.get(stored, "tags") || %Object{})

            if project != nil and Object.get(project, "archived_at") == nil,
              do:
                {:json, 422, PyJSON.object(detail: "Conversation #{id} is already in a project")},
              else: {:ok, Prompts.source_conversation_note(Model.get(stored, "title"), id)}
        end
    end
  end

  defp create_new(request, worker, id) do
    if worker != nil and profile_error(worker) != nil do
      profile_error(worker)
    else
      project =
        PyJSON.object(
          id: id,
          name: Model.get(request, "name"),
          description: Model.get(request, "description"),
          coordinator_conversation_id: nil,
          worker_agent_profile_id: hex(worker),
          own_working_dir: nil,
          archived_at: nil,
          created_at: now(),
          updated_at: now()
        )

      with {:ok, _} <- update(&(&1 ++ [project])), do: {:json, 201, project}
    end
  end

  # _start_new_coordinator: after the record exists; the record (and the
  # folder the server made) dropped when it fails.
  defp start_new_coordinator(project, new, note) do
    hex = Object.get(project, "id")
    picked = Model.get(new, "working_dir")

    own =
      if picked == nil,
        do:
          Path.join([
            Path.expand(Config.current().extra["workspace_path"] || "workspace/project"),
            "projects",
            hex
          ])

    result =
      with :ok <- make_own(own) do
        Coordinator.start(
          project,
          picked || own,
          new |> Model.get("agent_profile_id") |> then(&(&1 && to_string(&1))),
          Model.get(new, "title"),
          start_options(new),
          note
        )
      end

    case result do
      {:ok, info} ->
        coordinator = info |> Object.get("id") |> String.replace("-", "")

        updated =
          project
          |> Object.put("coordinator_conversation_id", coordinator)
          |> Object.put("own_working_dir", own)
          |> Object.put("updated_at", now())

        with {:ok, _} <-
               update(fn current ->
                 Enum.map(current, &if(Object.get(&1, "id") == hex, do: updated, else: &1))
               end),
             do: {:json, 201, updated}

      failure ->
        update(fn current -> Enum.reject(current, &(Object.get(&1, "id") == hex)) end)
        if own, do: rmtree(own)

        case failure do
          {:value_error, message} -> {:json, 422, PyJSON.object(detail: message)}
          :mkdir_failed -> {:server_error, 500, "Failed to make the project's workspace"}
          {:error, response} -> response
        end
    end
  end

  defp make_own(nil), do: :ok

  defp make_own(dir) do
    case File.mkdir_p(dir) do
      :ok -> :ok
      {:error, _} -> :mkdir_failed
    end
  end

  # NewProjectCoordinator.start_options, as plain JSON.
  defp start_options(new) do
    dumped = Model.dump(new, :plaintext)

    Enum.reduce(
      ~w(conversation_runtime agent_launch_additions confirmation_policy security_analyzer max_iterations),
      PyJSON.object(tags: Object.get(dumped, "tags") || %Object{}),
      fn name, acc ->
        case Object.get(dumped, name) do
          nil -> acc
          value -> Object.put(acc, name, value)
        end
      end
    )
  end

  defp hex(nil), do: nil
  defp hex(id), do: id |> to_string() |> String.replace("-", "")

  # _require_agent_profile: it exists and is not an ACP agent.
  defp profile_error(id) do
    id = to_string(id)
    agents = AgentStore.dir(ActorBox.Settings.Store.default_dir())

    case AgentStore.name_for_id(agents, id) do
      nil ->
        {:json, 404, PyJSON.object(detail: "Agent profile #{id} not found")}

      name ->
        case AgentStore.load(agents, name) do
          {:ok, %Model{name: "ACPAgentProfile"}} ->
            {:json, 422,
             PyJSON.object(
               detail:
                 "Agent profile #{id} runs an ACP agent, which cannot take the project's prompt and tools"
             )}

          _ ->
            nil
        end
    end
  end

  ## GET /api/projects/{project_id}

  @doc "`get_project`."
  def get(raw_id) do
    with :ok <- require_on(),
         {:ok, %{id: hex}} <- paths(id: path_uuid(raw_id, "project_id")),
         {:ok, projects} <- load(),
         {:ok, project} <- find(projects, hex) do
      {:json, 200, project}
    end
  end

  ## PATCH /api/projects/{project_id}

  @doc "`update_project`: an archived project is read-only (409)."
  def patch(raw_id, body) do
    with :ok <- require_on(),
         {:ok, hex, request} <- path_and_body(raw_id, "UpdateProjectRequest", body),
         {:ok, projects} <- load(),
         {:ok, _} <- find_open(projects, hex),
         {:ok, changes} <- changes(request, body) do
      flag = {__MODULE__, :updated}
      Process.put(flag, nil)

      result =
        update(fn current ->
          case Enum.find(current, &(Object.get(&1, "id") == hex)) do
            nil ->
              current

            _ ->
              changed = replace(current, hex, changes)
              Process.put(flag, Enum.find(changed, &(Object.get(&1, "id") == hex)))
              changed
          end
        end)

      updated = Process.delete(flag)

      with {:ok, _} <- result do
        if updated,
          do: {:json, 200, updated},
          else: {:json, 404, PyJSON.object(detail: "Project not found")}
      end
    end
  end

  defp changes(request, body) do
    name = Model.get(request, "name")
    description = Model.get(request, "description")
    worker = Model.get(request, "worker_agent_profile_id")

    changes =
      if(name != nil, do: [{"name", name}], else: []) ++
        if description != nil, do: [{"description", description}], else: []

    cond do
      not (match?(%Object{}, body) and Object.has_key?(body, "worker_agent_profile_id")) ->
        {:ok, changes}

      worker != nil and profile_error(worker) != nil ->
        profile_error(worker)

      true ->
        {:ok, changes ++ [{"worker_agent_profile_id", hex(worker)}]}
    end
  end

  @doc false
  def path_and_body(raw_id, model, body) do
    path = path_uuid(raw_id, "project_id")
    request = Requests.body(model, body)

    case {path, request} do
      {_, {:error, response}} ->
        response

      {{:ok, hex}, {:ok, request}} ->
        {:ok, hex, request}

      {path, request} ->
        path_errors = with {:error, errors} <- path, do: errors
        body_errors = with {:errors, errors} <- request, do: errors
        Requests.unprocessable(list(path_errors) ++ list(body_errors))
    end
  end

  defp list(errors) when is_list(errors), do: errors
  defp list(_), do: []

  ## DELETE /api/projects/{project_id}

  @doc "`delete_project`: with its conversations, files and memory."
  def delete(raw_id, query_string) do
    query = API.query(query_string)

    with :ok <- require_on(),
         {:ok, %{id: hex, with: with_conversations}} <-
           paths(
             id: path_uuid(raw_id, "project_id"),
             with: API.bool_param(query, "with_conversations", false)
           ) do
      if not with_conversations do
        {:json, 422,
         PyJSON.object(
           detail:
             "Deleting a project deletes its conversations; confirm with with_conversations=true, or archive the project to keep them"
         )}
      else
        with {:ok, projects} <- load(), {:ok, project} <- find(projects, hex) do
          delete_found(project, hex)
        end
      end
    end
  end

  defp delete_found(project, hex) do
    {conversations, _cipher, _catalog} = API.catalog()
    pending = Path.join([conversations, ".project-deletions", hex])

    failed =
      Enum.find_value(tagged(hex), fn {stored, _status, _tags} ->
        case Lifecycle.delete_member(hex(Model.get(stored, "id")), hex, pending) do
          true -> nil
          false -> :busy
          :worktree_failed -> :worktree_failed
        end
      end)

    cond do
      failed == :worktree_failed ->
        {:server_error, 500, "Failed to remove the conversation's worktree"}

      failed != nil ->
        {:json, 409,
         PyJSON.object(
           detail: "Project membership changed or a conversation is busy. Retry deletion."
         )}

      not rmtree(pending) ->
        {:server_error, 500, "Failed to delete the project's conversation history"}

      not delete_files(hex) ->
        {:server_error, 500, "Failed to delete the project's files"}

      true ->
        with :ok <- remove_own_working_dir(project),
             {:ok, _} <-
               update(fn current -> Enum.reject(current, &(Object.get(&1, "id") == hex)) end) do
          {:json, 200, PyJSON.object(deleted: true)}
        end
    end
  end

  # safe_rmtree: true when the folder is gone (or was never there).
  defp rmtree(path) do
    case File.rm_rf(path) do
      {:ok, _} -> not File.exists?(path)
      {:error, _, _} -> false
    end
  end

  # ProjectArtifactStore.delete_project, under the project's files lock.
  defp delete_files(hex) do
    root = Path.join(dir(), "projects")
    lock = Path.join([root, ".locks", hex <> ".lock"])

    try do
      ActorBox.Settings.Store.with_file_lock(Path.dirname(lock), lock, fn ->
        rmtree(Path.join(root, hex))
      end)
    rescue
      _ in ActorBox.FileLock.OpenError -> false
    end
  end

  # _remove_own_working_dir: unless a conversation outside the project
  # works in it.
  defp remove_own_working_dir(project) do
    case Object.get(project, "own_working_dir") do
      folder when is_binary(folder) and folder != "" ->
        hex = Object.get(project, "id")
        root = Path.expand(folder)
        {_dir, _cipher, catalog} = API.cataloged()

        others =
          for id <- catalog.order,
              record = catalog.records[id],
              record.status != "deleting",
              inside?(working_dir(record.stored), root),
              Object.get(Model.get(record.stored, "tags") || %Object{}, "project") != hex,
              do: id

        cond do
          others != [] -> :ok
          rmtree(root) -> :ok
          true -> {:server_error, 500, "Failed to remove the project's workspace"}
        end

      _ ->
        :ok
    end
  end

  defp working_dir(stored) do
    case Model.get(stored, "workspace") do
      %Model{} = workspace -> Model.get(workspace, "working_dir")
      %Object{} = workspace -> Object.get(workspace, "working_dir")
      _ -> nil
    end
  end

  defp inside?(nil, _root), do: false

  defp inside?(path, root) do
    path = Path.expand(path)
    path == root or String.starts_with?(path, root <> "/")
  end

  ## POST /api/projects/{project_id}/archive

  @doc "`archive_project`: its conversations archived, then the project marked."
  def archive(raw_id) do
    with :ok <- require_on(),
         {:ok, %{id: hex}} <- paths(id: path_uuid(raw_id, "project_id")),
         {:ok, projects} <- load(),
         {:ok, project} <- find(projects, hex) do
      # A member that cannot be archived (another server owns it: 409)
      # fails the archive, which leaves the project open for a retry.
      with :ok <- archive_members(hex),
           :ok <- archive_members(hex),
           :ok <- remove_own_working_dir(project) do
        flag = {__MODULE__, :archived}
        Process.put(flag, nil)

        result =
          update(fn current ->
            case Enum.find(current, &(Object.get(&1, "id") == hex)) do
              nil ->
                {:refuse, {:json, 404, PyJSON.object(detail: "Project not found")}}

              stored ->
                if Object.get(stored, "archived_at") != nil do
                  Process.put(flag, stored)
                  current
                else
                  changed =
                    replace(current, hex, [{"archived_at", now()}, {"own_working_dir", nil}])

                  Process.put(flag, Enum.find(changed, &(Object.get(&1, "id") == hex)))
                  changed
                end
            end
          end)

        archived = Process.delete(flag)

        with {:ok, _} <- result do
          if archived,
            do: {:json, 200, archived},
            else: {:json, 404, PyJSON.object(detail: "Project not found")}
        end
      end
    end
  end

  # archive_conversation answers False (here 404) for a conversation gone
  # meanwhile, which is skipped; any other failure is the archive's.
  defp archive_members(hex) do
    Enum.reduce_while(tagged(hex), :ok, fn {stored, _status, _tags}, :ok ->
      case Lifecycle.archive(hex(Model.get(stored, "id"))) do
        {:json, status, _} when status in [200, 404] -> {:cont, :ok}
        response -> {:halt, response}
      end
    end)
  end

  ## GET /api/projects/{project_id}/conversations

  @doc "`list_project_conversations`: the coordinator, then the rest by attention."
  def conversations(raw_id) do
    with :ok <- require_on(),
         {:ok, %{id: hex}} <- paths(id: path_uuid(raw_id, "project_id")),
         {:ok, projects} <- load(),
         {:ok, project} <- find(projects, hex) do
      coordinator_id = Object.get(project, "coordinator_conversation_id")
      rows = Enum.map(tagged(hex), &conversation/1)
      coordinator = Enum.find(rows, &(Object.get(&1, "conversation_id") == coordinator_id))

      others =
        rows
        |> Enum.reject(
          &(coordinator_id != nil and Object.get(&1, "conversation_id") == coordinator_id)
        )
        |> Enum.sort_by(&@attention_order[Object.get(&1, "attention")])

      {:json, 200,
       PyJSON.object(project_id: hex, coordinator: coordinator, conversations: others)}
    end
  end

  # list_tagged_conversations: newest-updated first, deleting ones left out;
  # `nil` for every conversation with a `project` tag.
  defp tagged(project_hex) do
    {_dir, _cipher, catalog} = API.cataloged()

    for id <- catalog.order,
        record = catalog.records[id],
        record.status != "deleting",
        tags = Model.get(record.stored, "tags") || %Object{},
        if(project_hex == nil,
          do: Object.has_key?(tags, "project"),
          else: Object.get(tags, "project") == project_hex
        ) do
      {record.stored, record.status, tags}
    end
    |> Enum.sort_by(
      fn {stored, _, _} -> PyDatetime.sort_key(Model.get(stored, "updated_at")) end,
      :desc
    )
  end

  @pull_request ~r/\A([A-Za-z0-9_.-]+)\/([A-Za-z0-9_.-]+)#(\d+)\z/

  # _conversation: a ProjectConversation.
  defp conversation({stored, status, tags}) do
    PyJSON.object(
      conversation_id: hex(Model.get(stored, "id")),
      title: Model.get(stored, "title"),
      execution_status: status,
      attention: Inbox.attention_of(status, tags),
      resolved: Inbox.resolved_by(tags),
      resolve_note: Inbox.resolve_note(tags),
      turn: Inbox.turn_outcome(tags),
      ask: Inbox.open_question(tags),
      pull_requests: pull_requests(Object.get(tags, "prs")),
      summary: blank_nil(Object.get(tags, "summary")),
      automation_id: blank_nil(Object.get(tags, "automationid")),
      parent_conversation_id: hex(Model.get(stored, "parent_conversation_id")),
      created_at: Model.get(stored, "created_at"),
      updated_at: Model.get(stored, "updated_at")
    )
  end

  defp blank_nil(v) when v in [nil, ""], do: nil
  defp blank_nil(v), do: v

  defp pull_requests(value) do
    for ref <- String.split(value || "", ","),
        [_, owner, repo, number] <- [Regex.run(@pull_request, ref)] do
      PyJSON.object(owner: owner, repo: repo, number: String.to_integer(number))
    end
  end

  ## GET /api/projects/{project_id}/usage

  @doc "`get_project_usage`."
  def usage(raw_id) do
    with :ok <- require_on(),
         {:ok, %{id: hex}} <- paths(id: path_uuid(raw_id, "project_id")),
         {:ok, projects} <- load(),
         {:ok, project} <- find(projects, hex) do
      {dir, cipher, catalog} = API.catalog()

      members =
        for {stored, _status, _tags} <- tagged(hex) do
          id = hex(Model.get(stored, "id"))

          usage =
            with record when record != nil <- catalog.records[id],
                 {:info, info} <- API.catalog_item(dir, cipher, record, %{}) do
              info |> Model.dump(:json) |> Object.get("stats") |> Object.get("usage_to_metrics")
            else
              _ -> nil
            end

          {id, Model.get(stored, "title"), usage}
        end

      {:json, 200,
       ActorBox.Projects.Usage.sum(
         hex,
         Object.get(project, "coordinator_conversation_id"),
         members
       )}
    end
  end

  ## DELETE /api/projects/{project_id}/conversations/{conversation_id}

  @doc "`remove_project_conversation`: its project tag and board state cleared."
  def remove_member(raw_project, raw_conversation) do
    with :ok <- require_on(),
         {:ok, %{project: hex, conversation: id}} <-
           paths(
             project: path_uuid(raw_project, "project_id"),
             conversation: path_uuid(raw_conversation, "conversation_id")
           ),
         {:ok, projects} <- load(),
         {:ok, project} <- find_open(projects, hex) do
      if Object.get(project, "coordinator_conversation_id") == id do
        {:json, 409, PyJSON.object(detail: "Conversation is the project's coordinator")}
      else
        case release_member(id, hex) do
          {:ok, true} -> {:json, 200, PyJSON.object(deleted: true)}
          {:ok, false} -> not_member()
          :not_found -> not_member()
          response -> response
        end
      end
    end
  end

  @doc false
  def not_member, do: {:json, 404, PyJSON.object(detail: "Conversation not in project")}

  # ProjectService.release_member: the project tag and the pull requests
  # go, and the attention tags too unless the inbox keeps them.
  defp release_member(id, hex) do
    dropped =
      if Inbox.enabled?(),
        do: Projects.reserved_tags() -- Inbox.board_tags(),
        else: Projects.reserved_tags()

    Lifecycle.change_tags(id, fn current ->
      if Object.get(current, "project") != hex do
        {:keep, false}
      else
        {:write, %Object{pairs: Enum.reject(current.pairs, fn {k, _} -> k in dropped end)}, true}
      end
    end)
  end

  ## POST .../conversations/{conversation_id}/resolve and /reopen

  @doc "`resolve_project_conversation` (`resolved` true) and `reopen_project_conversation`."
  def set_resolved(raw_project, raw_conversation, body, resolved) do
    with :ok <- require_on(),
         {:ok, %{project: hex, conversation: id}} <-
           paths(
             project: path_uuid(raw_project, "project_id"),
             conversation: path_uuid(raw_conversation, "conversation_id")
           ),
         {:ok, by} <- resolve_by(body, resolved),
         {:ok, projects} <- load(),
         {:ok, _} <- find_open(projects, hex) do
      {_dir, _cipher, catalog} = API.catalog()

      tags =
        case catalog.records[id] do
          nil -> nil
          record -> Model.get(record.stored, "tags") || %Object{}
        end

      cond do
        tags == nil or Object.get(tags, "project") != hex ->
          not_member()

        resolved and by == "agent" and Object.get(tags, "turn") == "asking" and
            not Object.has_key?(tags, "resolved") ->
          {:json, 409,
           PyJSON.object(
             detail:
               "This conversation asked the user a question they have not answered yet. It is theirs to answer: end your turn without resolving."
           )}

        resolved and by == "agent" ->
          Task.start(fn -> Inbox.set_resolved(id, true, "agent") end)
          {:empty, 202}

        true ->
          case Inbox.set_resolved(id, resolved, by) do
            {:ok, _} -> {:empty, 204}
            :not_found -> not_member()
            response -> response
          end
      end
    end
  end

  defp resolve_by(_body, false), do: {:ok, "user"}
  defp resolve_by(nil, true), do: {:ok, "user"}

  defp resolve_by(body, true) do
    with {:ok, request} <- validate("ResolveConversationRequest", body),
         do: {:ok, Model.get(request, "by")}
  end

  defp validate(name, body) do
    case Requests.body(name, body) do
      {:ok, request} -> {:ok, request}
      {:errors, errors} -> Requests.unprocessable(errors)
      {:error, response} -> response
    end
  end

  @doc false
  def py_repr(value), do: Validators.py_repr(value)
end
