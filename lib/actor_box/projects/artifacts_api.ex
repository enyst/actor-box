defmodule ActorBox.Projects.ArtifactsAPI do
  @moduledoc """
  The Python server's `projects_router.py`, artifacts: `GET` and `POST
  /api/projects/{id}/artifacts` (a multipart upload), `POST
  .../artifacts/from-conversation`, `GET` and `DELETE .../artifacts/{name}`,
  `GET .../versions` and `.../versions/{version}`, and `PUT .../channel`.
  Downloads are attachments (`application/octet-stream`) with
  `Content-Security-Policy: sandbox`, `X-Content-Type-Options: nosniff`
  and `X-Artifact-Version`.
  """

  alias ActorBox.{Access, IdleClock, Lax, PyJSON}
  alias ActorBox.Conversations.{API, Lifecycle, Loaded, Store}
  alias ActorBox.Files.Policy
  alias ActorBox.Projects.API, as: Projects
  alias ActorBox.Projects.{Artifacts, Channels, Comments}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.{Model, Validators}

  @bad_name "Invalid artifact name: use a flat file name of letters, digits, spaces and ._()+-, not starting with a dot"

  defp name(name) do
    if Artifacts.valid_name?(name),
      do: :ok,
      else: {:json, 400, PyJSON.object(detail: @bad_name)}
  end

  defp too_large,
    do:
      {:json, 413,
       PyJSON.object(detail: "Artifact is larger than #{Artifacts.max_bytes()} bytes")}

  defp not_found, do: {:json, 404, PyJSON.object(detail: "Artifact not found")}

  # _channel_name: the existing channel, as typed when it was made.
  defp channel_name(name) do
    case Channels.find(name) do
      nil -> unknown_channel(name)
      found -> {:ok, found}
    end
  end

  @doc false
  def unknown_channel(name),
    do:
      {:json, 400,
       PyJSON.object(
         detail:
           PyJSON.object(
             message: "No channel named #{Validators.py_repr(name)}",
             channels: Channels.list()
           )
       )}

  defp saved({:ok, record}), do: {:json, 201, record}

  defp saved({:conflict, current}) do
    message =
      case current do
        nil ->
          "The artifact does not exist; save it with no base_version"

        _ ->
          v = Object.get(current, "version")
          "The artifact is at version #{v}; read it and save again with base_version #{v}"
      end

    {:json, 409, PyJSON.object(detail: PyJSON.object(message: message, current: current))}
  end

  defp saved({:channel_gone, channel}), do: unknown_channel(channel)
  defp saved(:too_large), do: too_large()

  defp saved({:name_taken, other}),
    do:
      {:json, 409,
       PyJSON.object(
         detail: "Artifact #{Validators.py_repr(other)} differs from this name only in case"
       )}

  # _author: the token's member, else the project conversation the caller
  # says it acts for (X-OpenHands-Conversation). Only for the record.
  defp author(principal, headers, hex) do
    cond do
      principal != nil and principal.subject not in [nil, ""] ->
        {principal.subject, principal.name}

      true ->
        acting = principal && Access.acting_conversation(principal, headers)

        case acting && parse_uuid(acting) do
          nil ->
            {nil, nil}

          id ->
            {_dir, _cipher, catalog} = API.catalog()
            by = "conversation:" <> id

            case catalog.records[id] do
              nil ->
                {by, nil}

              record ->
                tags = Model.get(record.stored, "tags") || %Object{}

                if Object.get(tags, "project") == hex,
                  do: {by, Model.get(record.stored, "title")},
                  else: {by, nil}
            end
        end
    end
  end

  # uuid.UUID(text): braces, `urn:` and `uuid:` and dashes dropped, then 32
  # hex digits. The hex, or nil.
  defp parse_uuid(text) do
    hex =
      text
      |> String.replace("urn:", "")
      |> String.replace("uuid:", "")
      |> String.trim("{")
      |> String.trim("}")
      |> String.replace("-", "")

    if byte_size(hex) == 32 and match?({:ok, _}, Base.decode16(hex, case: :mixed)),
      do: String.downcase(hex),
      else: nil
  end

  defp project_path(raw_id), do: Projects.paths(id: Projects.path_uuid(raw_id, "project_id"))

  defp found_project(raw_id, open?) do
    with :ok <- Projects.require_on(),
         {:ok, %{id: hex}} <- project_path(raw_id),
         {:ok, projects} <- Projects.load(),
         {:ok, _} <-
           if(open?, do: Projects.find_open(projects, hex), else: Projects.find(projects, hex)) do
      {:ok, hex}
    end
  end

  ## GET /api/projects/{project_id}/artifacts

  @doc "`list_project_artifacts`: newest-updated first."
  def list(raw_id) do
    with {:ok, hex} <- found_project(raw_id, false) do
      {:json, 200, PyJSON.object(artifacts: Artifacts.list(hex))}
    end
  end

  ## POST /api/projects/{project_id}/artifacts

  @doc """
  `upload_project_artifact`: a multipart `file`, with an optional `name`
  (the file's own name otherwise) and `base_version`.
  """
  def upload(raw_id, form, principal, headers) do
    with :ok <- Projects.require_on(),
         {:ok, p} <-
           API.collect(
             id: Projects.path_uuid(raw_id, "project_id"),
             file: ActorBox.Files.API.file_field(form),
             name: form_text(form, "name"),
             base_version: form_int(form, "base_version")
           )
           |> unwrap(),
         {:ok, projects} <- Projects.load(),
         {:ok, _} <- Projects.find_open(projects, p.id) do
      {:file, temp, size, filename} = p.file
      artifact = p.name || Path.basename(filename || "")

      cond do
        size > Artifacts.max_bytes() ->
          too_large()

        not Artifacts.valid_name?(artifact) ->
          name(artifact)

        true ->
          {by, by_name} = author(principal, headers, p.id)

          saved(
            Artifacts.save(p.id, artifact, temp,
              source: "user",
              base_version: p.base_version,
              by: by,
              by_name: by_name
            )
          )
      end
    end
  end

  defp unwrap({:ok, values}), do: {:ok, values}
  defp unwrap({:error, response}), do: response

  # A form field FastAPI reads as `str | None`: the last one; empty is unset.
  defp form_text(form, key) do
    case form |> Enum.filter(fn {k, _} -> k == key end) |> List.last() do
      {_, {:field, ""}} -> {:ok, nil}
      {_, {:field, text}} -> {:ok, text}
      {_, {:file, _, _, _}} -> {:error, [string_type(key)]}
      nil -> {:ok, nil}
    end
  end

  defp string_type(key),
    do:
      PyJSON.object(
        type: "string_type",
        loc: ["body", key],
        msg: "Input should be a valid string",
        input: "UploadFile"
      )

  defp form_int(form, key) do
    case form_text(form, key) do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, text} ->
        case Lax.int(text) do
          {:ok, n} ->
            {:ok, n}

          {:error, type, msg} ->
            {:error, [PyJSON.object(type: type, loc: ["body", key], msg: msg, input: text)]}
        end

      error ->
        error
    end
  end

  ## POST /api/projects/{project_id}/artifacts/from-conversation

  @doc """
  `save_conversation_artifact`: a file of a member conversation's
  workspace (inside its working directory, links resolved) copied in.
  """
  def from_conversation(raw_id, body, principal) do
    with :ok <- Projects.require_on(),
         {:ok, hex, request} <-
           Projects.path_and_body(raw_id, "SaveConversationArtifactRequest", body),
         {:ok, projects} <- Projects.load(),
         {:ok, _} <- Projects.find_open(projects, hex) do
      id = request |> Model.get("conversation_id") |> to_string() |> String.replace("-", "")

      # A loaded conversation's stored record is read as it is, without
      # its state lock (get_event_service): the caller may be that
      # conversation's own write_artifact, whose step holds the lock.
      woken =
        case Loaded.get(Store.dir(), id) do
          %{stored: stored} ->
            {:woken, stored}

          nil ->
            Lifecycle.with_woken(
              id,
              fn _dir, _cipher, entry -> {:woken, entry.stored} end,
              Projects.not_member()
            )
        end

      with {:woken, stored} <- woken,
           :ok <- member(stored, hex),
           {:ok, channel} <- channel_option(Model.get(request, "channel")) do
        by =
          if principal != nil and principal.subject not in [nil, ""],
            do: {principal.subject, principal.name},
            else: {"conversation:" <> id, Model.get(stored, "title")}

        path = Model.get(request, "path")

        case open_workspace_file(working_dir(stored), path) do
          {:error, message} ->
            {:json, 400, PyJSON.object(detail: message)}

          {:ok, source} ->
            artifact =
              case Model.get(request, "name") do
                n when n in [nil, ""] -> Path.basename(path)
                n -> n
              end

            with :ok <- name(artifact) do
              {by, by_name} = by

              saved(
                Artifacts.save(
                  hex,
                  artifact,
                  source,
                  [
                    source: "agent",
                    base_version: Model.get(request, "base_version"),
                    conversation_id: id,
                    by: by,
                    by_name: by_name
                  ] ++ channel
                )
              )
            end
        end
      end
    end
  end

  defp member(stored, hex) do
    tags = Model.get(stored, "tags") || %Object{}
    if Object.get(tags, "project") == hex, do: :ok, else: Projects.not_member()
  end

  defp channel_option(nil), do: {:ok, []}

  defp channel_option(name) do
    with {:ok, found} <- channel_name(name), do: {:ok, [channel: found]}
  end

  defp working_dir(stored) do
    case Model.get(stored, "workspace") do
      %Model{} = workspace -> Model.get(workspace, "working_dir")
      %Object{} = workspace -> Object.get(workspace, "working_dir")
    end
  end

  @doc """
  `open_workspace_file`: the path resolved (links followed) must stay in
  the working directory and be a regular file. `{:ok, path}` or `{:error,
  message}`.
  """
  def open_workspace_file(working_dir, path) do
    root = Policy.resolve(working_dir)
    candidate = if Path.type(path) == :absolute, do: path, else: Path.join(root, path)
    resolved = Policy.resolve(candidate)

    cond do
      String.contains?(path, <<0>>) ->
        {:error, "Path is not a file"}

      not inside?(resolved, root) ->
        {:error, "Path is outside the conversation's workspace"}

      true ->
        case File.lstat(resolved) do
          {:ok, %File.Stat{type: :regular}} ->
            case File.open(resolved, [:read, :raw]) do
              {:ok, io} ->
                File.close(io)
                {:ok, resolved}

              {:error, _} ->
                {:error, "Path is not a file"}
            end

          _ ->
            {:error, "Path is not a file"}
        end
    end
  end

  defp inside?(path, "/"), do: String.starts_with?(path, "/")
  defp inside?(path, root), do: path == root or String.starts_with?(path, root <> "/")

  ## GET /api/projects/{project_id}/artifacts/{name}

  @doc "`download_project_artifact`: the current version's numbered copy."
  def download(raw_id, artifact) do
    IdleClock.mark()

    with {:ok, hex} <- found_project(raw_id, false),
         :ok <- name(artifact) do
      found =
        case Artifacts.get(hex, artifact) do
          nil -> nil
          {current, _} -> Artifacts.get_version(hex, artifact, Object.get(current, "version"))
        end

      case found do
        nil -> not_found()
        {record, path} -> file(record, path)
      end
    end
  end

  defp file(record, path) do
    {:file, path, Object.get(record, "name"),
     [
       {"content-security-policy", "sandbox"},
       {"x-content-type-options", "nosniff"},
       {"x-artifact-version", Integer.to_string(Object.get(record, "version"))}
     ]}
  end

  ## GET .../artifacts/{name}/versions

  @doc "`list_artifact_versions`: newest first."
  def versions(raw_id, artifact) do
    with {:ok, hex} <- found_project(raw_id, false),
         :ok <- name(artifact) do
      case Artifacts.versions(hex, artifact) do
        [] -> not_found()
        versions -> {:json, 200, PyJSON.object(versions: versions)}
      end
    end
  end

  ## GET .../artifacts/{name}/versions/{version}

  @doc "`download_artifact_version`."
  def download_version(raw_id, artifact, raw_version) do
    with :ok <- Projects.require_on(),
         {:ok, p} <-
           API.collect(
             id: Projects.path_uuid(raw_id, "project_id"),
             version: path_int(raw_version, "version")
           )
           |> unwrap(),
         {:ok, projects} <- Projects.load(),
         {:ok, _} <- Projects.find(projects, p.id),
         :ok <- name(artifact) do
      case Artifacts.get_version(p.id, artifact, p.version) do
        nil -> {:json, 404, PyJSON.object(detail: "Artifact version not found")}
        {record, path} -> file(record, path)
      end
    end
  end

  defp path_int(raw, key) do
    case Lax.int(raw) do
      {:ok, n} ->
        {:ok, n}

      {:error, type, msg} ->
        {:error, [PyJSON.object(type: type, loc: ["path", key], msg: msg, input: raw)]}
    end
  end

  ## PUT .../artifacts/{name}/channel

  @doc "`set_artifact_channel`: filed in a channel, or (null) taken out."
  def set_channel(raw_id, artifact, body) do
    with :ok <- Projects.require_on(),
         {:ok, hex, request} <- Projects.path_and_body(raw_id, "SetArtifactChannelRequest", body),
         {:ok, projects} <- Projects.load(),
         {:ok, _} <- Projects.find_open(projects, hex) do
      wanted = Model.get(request, "channel")

      with {:ok, channel} <- if(wanted == nil, do: {:ok, nil}, else: channel_name(wanted)),
           :ok <- name(artifact) do
        case Artifacts.set_channel(hex, artifact, channel) do
          {:ok, record} -> {:json, 200, record}
          :not_found -> not_found()
          {:channel_gone, _} -> unknown_channel(wanted || "")
        end
      end
    end
  end

  ## DELETE .../artifacts/{name}

  @doc "`delete_project_artifact`: with its versions and comments."
  def delete(raw_id, artifact) do
    with {:ok, hex} <- found_project(raw_id, true),
         :ok <- name(artifact) do
      if Artifacts.delete(hex, artifact),
        do: {:json, 200, PyJSON.object(deleted: true)},
        else: not_found()
    end
  end

  ## Comments

  defp require_artifact(hex, artifact) do
    with :ok <- name(artifact) do
      case Artifacts.get(hex, artifact) do
        nil -> not_found()
        {record, path} -> {:ok, record, path}
      end
    end
  end

  defp comment_not_found, do: {:json, 404, PyJSON.object(detail: "Comment not found")}

  @doc "`list_artifact_comments`: the current version and every thread on it."
  def comments(raw_id, artifact) do
    with {:ok, hex} <- found_project(raw_id, false),
         {:ok, record, path} <- require_artifact(hex, artifact) do
      comments = Comments.list(hex, artifact)

      text =
        if comments != [] and Comments.takes_comments?(artifact),
          do: path |> File.read!() |> String.replace_invalid(),
          else: nil

      {:json, 200, PyJSON.object(artifact: record, threads: threads(comments, record, text))}
    end
  end

  # _threads: each thread with its replies; a reply before its thread is dropped.
  defp threads(comments, record, text) do
    plain = text && Comments.plain_text(text)
    version = Object.get(record, "version")

    {order, threads} =
      Enum.reduce(comments, {[], %{}}, fn comment, {order, threads} ->
        id = Object.get(comment, "id")

        case Object.get(comment, "parent_id") do
          nil ->
            anchor = Object.get(comment, "anchor")

            outdated =
              plain != nil and anchor != nil and Object.get(comment, "version") != version and
                not Comments.quote_found?(Object.get(anchor, "quote"), plain)

            {[id | order], Map.put(threads, id, {comment, [], outdated})}

          parent ->
            case threads do
              %{^parent => {c, replies, outdated}} ->
                {order, Map.put(threads, parent, {c, [comment | replies], outdated})}

              _ ->
                {order, threads}
            end
        end
      end)

    order
    |> Enum.reverse()
    |> Enum.map(fn id ->
      {comment, replies, outdated} = threads[id]

      %Object{
        pairs: comment.pairs ++ [{"replies", Enum.reverse(replies)}, {"outdated", outdated}]
      }
    end)
  end

  @doc "`add_artifact_comment`: a thread on a Markdown artifact, or a reply."
  def add_comment(raw_id, artifact, body, principal, headers) do
    with :ok <- Projects.require_on(),
         {:ok, hex, request} <- Projects.path_and_body(raw_id, "NewCommentRequest", body),
         {:ok, projects} <- Projects.load(),
         {:ok, _} <- Projects.find_open(projects, hex),
         {:ok, record, _path} <- require_artifact(hex, artifact) do
      current = Object.get(record, "version")

      version =
        case Model.get(request, "version") do
          v when v in [nil, 0] -> current
          v -> v
        end

      cond do
        not Comments.takes_comments?(Object.get(record, "name")) ->
          {:json, 400, PyJSON.object(detail: "Only Markdown artifacts take comments")}

        version > current or version < 1 ->
          {:json, 400,
           PyJSON.object(detail: "No version #{version}; the current one is #{current}")}

        true ->
          {by, by_name} = author(principal, headers, hex)

          anchor =
            case Model.get(request, "anchor") do
              nil -> nil
              %Model{} = a -> Model.dump(a, :json)
              other -> other
            end

          result =
            Comments.add(hex, Object.get(record, "name"), %{
              body: Model.get(request, "body"),
              version: version,
              parent_id: Model.get(request, "parent_id"),
              anchor: anchor,
              by: by,
              by_name: by_name
            })

          case result do
            {:ok, comment} -> {:json, 201, comment}
            :not_found -> comment_not_found()
          end
      end
    end
  end

  @doc "`resolve_artifact_comment` and `reopen_artifact_comment`."
  def set_comment_resolved(raw_id, artifact, comment_id, resolved, principal, headers) do
    with {:ok, hex} <- found_project(raw_id, true),
         {:ok, record, _path} <- require_artifact(hex, artifact) do
      {by, by_name} = author(principal, headers, hex)

      case Comments.set_resolved(
             hex,
             Object.get(record, "name"),
             comment_id,
             resolved,
             by,
             by_name
           ) do
        {:ok, comment} -> {:json, 200, comment}
        :not_found -> comment_not_found()
      end
    end
  end
end
