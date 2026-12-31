defmodule ActorBox.Projects.MemoryAPI do
  @moduledoc """
  The Python server's `projects_router.py`, project memory and a member's
  transcript: `GET /api/projects/{id}/memory`, `GET`, `PUT` and `DELETE
  .../memory/{name}`, and `GET .../conversations/{conversation_id}/messages`.
  """

  alias ActorBox.PyJSON
  alias ActorBox.Conversations.{API, EventLog, Lifecycle, Store}
  alias ActorBox.Projects.API, as: Projects
  alias ActorBox.Projects.Memory
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model

  @bad_name "Memory files are MEMORY.md or lowercase names of letters, digits and ._- ending in .md"

  defp name(name) do
    if Memory.valid_name?(name),
      do: :ok,
      else: {:json, 400, PyJSON.object(detail: @bad_name)}
  end

  defp memory_not_found, do: {:json, 404, PyJSON.object(detail: "Memory file not found")}

  defp conflict(current) do
    {:json, 409,
     PyJSON.object(
       detail:
         PyJSON.object(
           message: "The memory file changed since that revision",
           current: current && Memory.with_content(current)
         )
     )}
  end

  ## GET /api/projects/{project_id}/memory

  @doc "`list_project_memory`."
  def list(raw_id) do
    with :ok <- Projects.require_on(),
         {:ok, %{id: hex}} <- Projects.paths(id: Projects.path_uuid(raw_id, "project_id")),
         {:ok, projects} <- Projects.load(),
         {:ok, _} <- Projects.find(projects, hex) do
      {:json, 200, PyJSON.object(files: Enum.map(Memory.list(hex), &Memory.entry/1))}
    end
  end

  ## GET /api/projects/{project_id}/memory/{name}

  @doc "`read_project_memory`."
  def read(raw_id, file) do
    with :ok <- Projects.require_on(),
         {:ok, %{id: hex}} <- Projects.paths(id: Projects.path_uuid(raw_id, "project_id")),
         {:ok, projects} <- Projects.load(),
         {:ok, _} <- Projects.find(projects, hex),
         :ok <- name(file) do
      case Memory.get(hex, file) do
        nil -> memory_not_found()
        found -> {:json, 200, Memory.with_content(found)}
      end
    end
  end

  ## PUT /api/projects/{project_id}/memory/{name}

  @doc "`write_project_memory`."
  def write(raw_id, file, body) do
    with :ok <- Projects.require_on(),
         {:ok, hex, request} <- Projects.path_and_body(raw_id, "WriteMemoryRequest", body),
         {:ok, projects} <- Projects.load(),
         {:ok, _} <- Projects.find_open(projects, hex),
         :ok <- name(file) do
      content = Model.get(request, "content")

      case Memory.write(hex, file, content, Model.get(request, "base_revision")) do
        {:ok, written} ->
          {:json, 200, Memory.with_content(written)}

        {:conflict, current} ->
          conflict(current)

        :too_large ->
          {:json, 413,
           PyJSON.object(detail: "Memory files are at most #{div(Memory.max_bytes(), 1024)} KiB")}
      end
    end
  end

  ## DELETE /api/projects/{project_id}/memory/{name}

  @doc "`delete_project_memory`: with `base_revision`, only if unchanged."
  def delete(raw_id, file, query_string) do
    base = API.last(API.query(query_string), "base_revision")

    with :ok <- Projects.require_on(),
         {:ok, %{id: hex}} <- Projects.paths(id: Projects.path_uuid(raw_id, "project_id")),
         {:ok, projects} <- Projects.load(),
         {:ok, _} <- Projects.find_open(projects, hex),
         :ok <- name(file) do
      case Memory.delete(hex, file, base) do
        :ok -> {:json, 200, PyJSON.object(deleted: true)}
        :not_found -> memory_not_found()
        {:conflict, current} -> conflict(current)
      end
    end
  end

  ## GET /api/projects/{project_id}/conversations/{conversation_id}/messages

  @text_max 4000

  @doc """
  `read_project_conversation`: a member's latest messages (the user's, the
  agent's, other conversations') and the agent's `finish`, on the active
  branch, oldest first. An archived member stays readable; a reader does
  not wake a conversation.
  """
  def transcript(raw_project, raw_conversation, query_string, principal) do
    query = API.query(query_string)

    with :ok <- Projects.require_on(),
         {:ok, %{project: hex, conversation: id, limit: limit}} <-
           Projects.paths(
             project: Projects.path_uuid(raw_project, "project_id"),
             conversation: Projects.path_uuid(raw_conversation, "conversation_id"),
             limit: limit(query)
           ),
         {:ok, projects} <- Projects.load(),
         {:ok, _} <- Projects.find(projects, hex) do
      {dir, _cipher, catalog} = API.catalog()
      record = catalog.records[id]

      if record != nil and Store.archived?(dir, id) do
        if member?(record.stored, hex),
          do: archived(Path.join(dir, id), id, limit),
          else: Projects.not_member()
      else
        Lifecycle.with_service(
          id,
          principal,
          fn entry ->
            if member?(entry.stored, hex) do
              conv_dir = Path.join(dir, id)

              answer(
                conv_dir,
                id,
                Model.get(entry.state, "leaf_event_id"),
                Model.get(entry.state, "head_is_empty"),
                limit
              )
            else
              Projects.not_member()
            end
          end,
          Projects.not_member()
        )
      end
    end
  end

  defp member?(stored, hex) do
    tags = Model.get(stored, "tags") || %Object{}
    Object.get(tags, "project") == hex
  end

  defp archived(conv_dir, id, limit) do
    with {:ok, raw} <- File.read(Path.join(conv_dir, "base_state.json")),
         {:ok, %Object{} = state} <- PyJSON.decode(raw) do
      answer(
        conv_dir,
        id,
        Object.get(state, "leaf_event_id"),
        Object.get(state, "head_is_empty") == true,
        limit
      )
    else
      _ -> Projects.not_member()
    end
  end

  defp answer(conv_dir, id, leaf_event_id, head_is_empty, limit) do
    events = EventLog.read(conv_dir)
    leaf = EventLog.active_leaf(events, leaf_event_id, head_is_empty)

    messages =
      events
      |> EventLog.active_branch(leaf)
      |> Enum.reverse()
      |> Stream.map(&message/1)
      |> Stream.reject(&is_nil/1)
      |> Enum.take(limit)
      |> Enum.reverse()

    {:json, 200, PyJSON.object(conversation_id: id, messages: messages)}
  end

  defp message(event) do
    picked =
      case Object.get(event, "kind") do
        "MessageEvent" ->
          {ActorBox.Conversations.AutoTitle.message_text(
             Object.get(event, "llm_message") || %Object{}
           ), false, Object.get(event, "sender")}

        "ActionEvent" ->
          action = Object.get(event, "action")

          if Object.get(event, "source") == "agent" and match?(%Object{}, action) and
               Object.get(action, "kind") == "FinishAction",
             do: {Object.get(action, "message"), true, nil},
             else: nil

        _ ->
          nil
      end

    case picked do
      nil ->
        nil

      {text, finish, sender} ->
        PyJSON.object(
          id: Object.get(event, "id"),
          source: Object.get(event, "source"),
          sender: sender,
          text: cut(String.trim(text || "")),
          finish: finish,
          timestamp: Object.get(event, "timestamp")
        )
    end
  end

  # Cut at 4000 code points, as Python's len and slice count.
  defp cut(text) do
    points = String.to_charlist(text)

    if length(points) > @text_max,
      do:
        (points |> Enum.take(@text_max) |> List.to_string() |> String.trim_trailing()) <>
          " [... cut]",
      else: text
  end

  # `limit`: int, ge=1, le=100, default 20.
  defp limit(query) do
    loc = ["query", "limit"]

    case API.last(query, "limit") do
      nil ->
        {:ok, 20}

      raw ->
        case ActorBox.Lax.int(raw) do
          {:ok, n} when n < 1 ->
            {:error, [bound("greater_than_equal", loc, "greater than or equal to 1", raw, ge: 1)]}

          {:ok, n} when n > 100 ->
            {:error, [bound("less_than_equal", loc, "less than or equal to 100", raw, le: 100)]}

          {:ok, n} ->
            {:ok, n}

          {:error, type, msg} ->
            {:error, [PyJSON.object(type: type, loc: loc, msg: msg, input: raw)]}
        end
    end
  end

  defp bound(type, loc, words, raw, ctx),
    do:
      PyJSON.object(
        type: type,
        loc: loc,
        msg: "Input should be " <> words,
        input: raw,
        ctx: PyJSON.object(ctx)
      )
end
