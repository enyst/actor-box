defmodule ActorBox.Files.API do
  @moduledoc """
  The file routes of the Python server's `file_router.py`:
  `file_discovery_router` (`GET /api/file/home`, `GET /api/file/search_subdirs`)
  and `file_router` (`POST /api/file/upload`, `GET /api/file/download`,
  `POST /api/file/create_directory`, `GET /api/file/download-trajectory/{id}`,
  `GET /api/file/archive`).

  Answers are `{:json, status, body}` (a 5xx as `{:server_error, ...}`),
  or `{:file, path, filename}` / `{:temp_file, path, filename}` for a
  download, which the router sends as Starlette's `FileResponse` would.

  Filesystem errors are worded as Python words them: `str(OSError)`
  (`[Errno 1] Operation not permitted: '/path'`) where the server shows it,
  and the failing path as `Path.mkdir(parents=True, exist_ok=True)` reports
  it, one level at a time.
  """

  alias ActorBox.{Config, IdleClock, PyJSON, Requests}
  alias ActorBox.Conversations.API, as: ConversationsAPI
  alias ActorBox.Conversations.{Lifecycle, Store}
  alias ActorBox.Files.{Form, Policy, Trajectory}
  alias ActorBox.Settings.{Model, Validators}

  ## GET /api/file/home

  @doc "`get_home_directory`."
  def home(query_string) do
    query = ConversationsAPI.query(query_string)

    with {:ok, p} <-
           ConversationsAPI.collect(
             include_hidden: ConversationsAPI.bool_param(query, "include_hidden", false)
           ) do
      config = Config.current()
      home = Policy.home()
      policy = Policy.current(config)

      root =
        case Policy.check_resolved(policy, policy.root) do
          {:ok, root} -> if File.dir?(root), do: root
          {:error, _} -> nil
        end

      worktrees =
        Policy.resolve(config.extra["conversation_worktree_root"] || "workspace/worktrees")

      {:json, 200,
       PyJSON.object(
         home: home,
         workspace_root: root,
         worktree_root: worktrees,
         favorites: Enum.map(favorites(home, p.include_hidden), &entry(:label, &1, home)),
         locations: [PyJSON.object(label: "/", path: "/")]
       )}
    end
  end

  # `_list_home_favorites`: top-level folders (no symlinks), by lower-case
  # name, at most 50.
  defp favorites(home, include_hidden) do
    case File.ls(home) do
      {:ok, names} ->
        names
        |> Enum.reject(&(not include_hidden and String.starts_with?(&1, ".")))
        |> Enum.filter(&directory?(Path.join(home, &1)))
        |> Enum.sort_by(&String.downcase/1)
        |> Enum.take(50)

      {:error, _} ->
        []
    end
  end

  defp entry(key, name, base), do: PyJSON.object([{key, name}, {:path, Policy.join(base, name)}])

  defp directory?(path), do: match?({:ok, %File.Stat{type: :directory}}, File.lstat(path))

  ## GET /api/file/search_subdirs

  @doc "`search_subdirs`."
  def search_subdirs(query_string, principal) do
    query = ConversationsAPI.query(query_string)

    params = [
      path: required(query, "path"),
      page_id: {:ok, last(query, "page_id")},
      limit: limit(query),
      include_hidden: ConversationsAPI.bool_param(query, "include_hidden", false)
    ]

    with {:ok, p} <- ConversationsAPI.collect(params),
         :ok <- absolute(p.path),
         policy = Policy.current(),
         {:ok, resolved} <- resolved(policy, p.path, principal),
         :ok <- existing_directory(p.path) do
      target = Policy.pure(p.path)

      case File.ls(target) do
        {:ok, names} ->
          entries =
            names
            |> Enum.reject(&(not p.include_hidden and String.starts_with?(&1, ".")))
            |> Enum.reject(&(Policy.join(resolved, &1) in policy.protected))
            |> Enum.filter(&directory?(Path.join(target, &1)))
            |> Enum.sort_by(&{String.downcase(&1), &1})

          start = start_index(entries, p.page_id)
          page = entries |> Enum.drop(start) |> Enum.take(p.limit)
          next = Enum.at(entries, start + p.limit)

          {:json, 200,
           PyJSON.object(
             items: Enum.map(page, &entry(:name, &1, target)),
             next_page_id: next
           )}

        {:error, reason} when reason in [:eacces, :eperm] ->
          {:json, 403, %{detail: "Permission denied: " <> os_error(reason, target)}}

        {:error, reason} ->
          {:server_error, 500, os_error(reason, target)}
      end
    end
  end

  # A reader sees only what the file routes would serve.
  defp resolved(policy, path, %{role: :read}), do: Policy.check(policy, path)
  defp resolved(_policy, path, _principal), do: {:ok, Policy.resolve(path)}

  defp existing_directory(path) do
    cond do
      not File.exists?(path) -> {:json, 404, %{detail: "Directory not found"}}
      not File.dir?(path) -> {:json, 400, %{detail: "Path is not a directory"}}
      true -> :ok
    end
  end

  defp start_index(_entries, page_id) when page_id in [nil, ""], do: 0

  defp start_index(entries, page_id) do
    Enum.find_index(entries, &(&1 == page_id)) ||
      Enum.find_index(entries, &(String.downcase(&1) == page_id)) || 0
  end

  ## POST /api/file/upload

  @doc "`upload_file_query`, with the form read before authentication."
  def upload(query_string, form) do
    query = ConversationsAPI.query(query_string)

    with {:ok, p} <- ConversationsAPI.collect(path: required(query, "path"), file: file(form)),
         :ok <- IdleClock.mark(),
         :ok <- absolute(p.path) do
      {:file, temp, size, _filename} = p.file
      target = Policy.pure(p.path)
      parent = Policy.parent(target)

      cond do
        String.contains?(parent, <<0>>) ->
          upload_failed("mkdir: embedded null character in path")

        String.contains?(target, <<0>>) ->
          upload_failed("embedded null byte")

        true ->
          with :ok <- upload_mkdir(parent),
               :ok <- copy(temp, target) do
            {:json, 200, PyJSON.object(success: true, file_size: size)}
          end
      end
    end
  end

  defp upload_mkdir(parent) do
    case mkdir_p(parent) do
      :ok -> :ok
      {:error, reason, _} when reason in [:eexist, :enotdir] -> parent_not_directory()
      {:error, :eisdir, _} -> path_is_directory()
      {:error, reason, path} -> upload_failed(os_error(reason, path))
    end
  end

  defp copy(temp, target) do
    case File.open(target, [:write, :raw, :binary]) do
      {:ok, out} ->
        try do
          {:ok, in_io} = File.open(temp, [:read, :raw, :binary])

          try do
            {:ok, _} = :file.copy(in_io, out)
            :ok
          after
            File.close(in_io)
          end
        after
          File.close(out)
        end

      {:error, :eisdir} ->
        path_is_directory()

      {:error, reason} when reason in [:eexist, :enotdir] ->
        parent_not_directory()

      {:error, reason} ->
        upload_failed(os_error(reason, target))
    end
  end

  defp path_is_directory, do: {:json, 400, %{detail: "Path is a directory"}}

  defp parent_not_directory,
    do: {:json, 400, %{detail: "A parent of the path is not a directory"}}

  defp upload_failed(message), do: {:server_error, 500, "Failed to upload file: " <> message}

  # `file: UploadFile = File()`: the last `file` item; an empty text field
  # is missing, any other text a value error.
  defp file(form) do
    loc = ["body", "file"]

    case form |> Enum.filter(fn {name, _} -> name == "file" end) |> List.last() do
      {_, {:file, _, _, _} = upload} ->
        {:ok, upload}

      {_, {:field, text}} when text != "" ->
        message = "Expected UploadFile, received: <class 'str'>"

        {:error,
         [
           PyJSON.object(
             type: "value_error",
             loc: loc,
             msg: "Value error, " <> message,
             input: text,
             ctx: PyJSON.object(error: message)
           )
         ]}

      _ ->
        {:error, [missing(loc)]}
    end
  end

  @doc false
  def form_cleanup(form), do: Form.cleanup(form)

  @doc "A required `UploadFile` form field named `file`, as FastAPI validates it."
  def file_field(form), do: file(form)

  ## POST /api/file/create_directory

  @doc "`create_directory`."
  def create_directory(query_string) do
    query = ConversationsAPI.query(query_string)

    with {:ok, p} <- ConversationsAPI.collect(path: required(query, "path")),
         :ok <- IdleClock.mark(),
         :ok <- absolute(p.path) do
      target = Policy.pure(p.path)

      result =
        if String.contains?(target, <<0>>),
          do: {:error, :null, target},
          else: mkdir_p(target)

      case result do
        :ok ->
          {:json, 200, PyJSON.object(success: true)}

        {:error, reason, _} when reason in [:eexist, :enotdir] ->
          {:json, 400, %{detail: "Path exists and is not a directory"}}

        {:error, reason, path} when reason in [:eacces, :eperm] ->
          {:json, 403, %{detail: "Permission denied: " <> os_error(reason, path)}}

        {:error, :null, _} ->
          {:server_error, 500,
           "Failed to create directory: mkdir: embedded null character in path"}

        {:error, reason, path} ->
          {:server_error, 500, "Failed to create directory: " <> os_error(reason, path)}
      end
    end
  end

  # `Path(path).mkdir(parents=True, exist_ok=True)`: `:ok` or
  # `{:error, posix, path}` naming the level that failed.
  defp mkdir_p(path) do
    case :file.make_dir(path) do
      :ok ->
        :ok

      {:error, :enoent} ->
        parent = Policy.parent(path)

        if parent == path do
          {:error, :enoent, path}
        else
          with :ok <- mkdir_p(parent), do: mkdir_exist_ok(path)
        end

      {:error, reason} ->
        if File.dir?(path), do: :ok, else: {:error, reason, path}
    end
  end

  defp mkdir_exist_ok(path) do
    case :file.make_dir(path) do
      :ok -> :ok
      {:error, :enoent} -> {:error, :enoent, path}
      {:error, reason} -> if File.dir?(path), do: :ok, else: {:error, reason, path}
    end
  end

  ## GET /api/file/download

  @doc "`download_file_query`: the policy's `open_file`."
  def download(query_string) do
    query = ConversationsAPI.query(query_string)

    with {:ok, p} <- ConversationsAPI.collect(path: required(query, "path")),
         :ok <- IdleClock.mark(),
         :ok <- absolute(p.path) do
      if String.contains?(p.path, <<0>>) do
        {:server_error, 500, "Failed to download file: lstat: embedded null character in path"}
      else
        policy = Policy.current()

        with {:ok, resolved} <- Policy.check(policy, p.path) do
          open_file(resolved)
        end
      end
    end
  end

  # The checks `os.open(resolved, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)` and
  # `fstat` make: a missing file is 404, a folder or a special file 400, any
  # other refusal (a component that is a file, a name too long, a socket, a
  # symlink swapped in) 403.
  @s_ifmt 0o170000
  @s_ifsock 0o140000

  defp open_file(resolved) do
    case File.lstat(resolved) do
      {:ok, %File.Stat{type: :regular}} ->
        case File.open(resolved, [:read, :raw]) do
          {:ok, io} ->
            File.close(io)
            {:file, resolved, Policy.name(resolved)}

          {:error, :enoent} ->
            {:json, 404, %{detail: "File not found"}}

          {:error, _} ->
            outside()
        end

      {:ok, %File.Stat{type: :directory}} ->
        {:json, 400, %{detail: "Path is not a file"}}

      {:ok, %File.Stat{type: :symlink}} ->
        outside()

      {:ok, %File.Stat{mode: mode}} ->
        if Bitwise.band(mode, @s_ifmt) == @s_ifsock,
          do: outside(),
          else: {:json, 400, %{detail: "Path is not a regular file"}}

      {:error, :enoent} ->
        {:json, 404, %{detail: "File not found"}}

      {:error, _} ->
        outside()
    end
  end

  defp outside, do: {:json, 403, %{detail: Policy.outside()}}

  ## GET /api/file/download-trajectory/{conversation_id}

  @doc "`download_trajectory`."
  def download_trajectory(raw_id) do
    case ConversationsAPI.uuid(raw_id, ["path", "conversation_id"]) do
      {:error, errors} ->
        Requests.unprocessable(errors)

      {:ok, hex} ->
        conversations = Store.dir()
        dir = Path.join(conversations, hex)

        if File.dir?(dir) do
          Trajectory.remove_stale(conversations)
          {:temp_file, Trajectory.build(dir, conversations, hex), hex <> ".zip"}
        else
          {:json, 404, %{detail: "Conversation not found"}}
        end
    end
  end

  ## GET /api/file/archive

  @doc "`archive_directory`: refused before anything else on this server."
  def archive, do: {:json, 403, %{detail: "Workspace archives are disabled in Experimental"}}

  ## /api/conversations/{runtime_conversation_id}/file/...

  @doc """
  The conversation-addressed aliases of the file routes
  (`runtime_router.py`'s `bind_local_conversation_runtime`, then the
  route): an invalid conversation id is a 422 together with the route's
  own parameter errors (`endpoint_errors`); an archived conversation 410,
  an unknown one 404; otherwise the conversation is woken and a `path` or
  `workspace_dir` query parameter (the last of each) must resolve inside
  its workspace (422), a trajectory must be its own, and then `run` answers.
  """
  def runtime(raw_id, query_string, endpoint_errors, run, trajectory_id \\ nil) do
    case ConversationsAPI.uuid(raw_id, ["path", "runtime_conversation_id"]) do
      {:error, errors} ->
        Requests.unprocessable(errors ++ endpoint_errors.())

      {:ok, hex} ->
        Lifecycle.with_woken(
          hex,
          fn _dir, _cipher, entry ->
            working_dir = entry.stored |> Model.get("workspace") |> Model.get("working_dir")
            query = ConversationsAPI.query(query_string)

            with :ok <- inside(query, "path", working_dir),
                 :ok <- inside(query, "workspace_dir", working_dir),
                 :ok <- own_trajectory(trajectory_id, hex) do
              if is_function(run, 1), do: run.(working_dir), else: run.()
            end
          end,
          {:json, 404, %{detail: "Conversation not found"}}
        )
    end
  end

  defp inside(query, name, working_dir) do
    case last(query, name) do
      nil ->
        :ok

      path ->
        if Policy.absolute?(path) and
             Policy.relative_to?(Policy.resolve(path), Policy.resolve(working_dir)),
           do: :ok,
           else: {:json, 422, %{detail: "#{name} must be inside the conversation workspace"}}
    end
  end

  defp own_trajectory(nil, _hex), do: :ok

  # `UUID(trajectory_id) == runtime_conversation_id`, with `uuid.UUID`'s
  # lenient parsing (`urn:`, `uuid:`, braces and hyphens dropped).
  defp own_trajectory(raw, hex) do
    candidate =
      raw
      |> String.replace(["urn:", "uuid:"], "")
      |> String.trim_leading("{")
      |> String.trim_trailing("}")
      |> String.replace("-", "")
      |> String.trim()

    cond do
      byte_size(candidate) != 32 or not String.match?(candidate, ~r/\A[0-9a-fA-F]+\z/) ->
        {:json, 422, %{detail: "Invalid trajectory conversation id"}}

      String.downcase(candidate) != hex ->
        {:json, 422, %{detail: "Trajectory must belong to the selected conversation"}}

      true ->
        :ok
    end
  end

  @doc "The parameter errors of a route taking a `path` query (and a `file`)."
  def path_errors(query_string, form \\ nil) do
    query = ConversationsAPI.query(query_string)
    errors(required(query, "path")) ++ if(form, do: errors(file(form)), else: [])
  end

  @doc "The parameter errors of the trajectory route."
  def trajectory_errors(raw_id),
    do: errors(ConversationsAPI.uuid(raw_id, ["path", "conversation_id"]))

  defp errors({:ok, _}), do: []
  defp errors({:error, errors}), do: errors

  ## Parameters and errors

  defp last(query, name) do
    Enum.reduce(query, nil, fn {k, v}, found -> if k == name, do: v, else: found end)
  end

  defp required(query, name) do
    case last(query, name) do
      nil -> {:error, [missing(["query", name])]}
      value -> {:ok, value}
    end
  end

  defp missing(loc),
    do: PyJSON.object(type: "missing", loc: loc, msg: "Field required", input: nil)

  # `int` with gt=0, le=100, default 100.
  defp limit(query) do
    case last(query, "limit") do
      nil ->
        {:ok, 100}

      raw ->
        loc = ["query", "limit"]

        case ActorBox.Lax.int(raw) do
          {:ok, n} when n <= 0 ->
            {:error,
             [
               PyJSON.object(
                 type: "greater_than",
                 loc: loc,
                 msg: "Input should be greater than 0",
                 input: raw,
                 ctx: PyJSON.object(gt: 0)
               )
             ]}

          {:ok, n} when n > 100 ->
            {:error,
             [
               PyJSON.object(
                 type: "less_than_equal",
                 loc: loc,
                 msg: "Input should be less than or equal to 100",
                 input: raw,
                 ctx: PyJSON.object(le: 100)
               )
             ]}

          {:ok, n} ->
            {:ok, n}

          {:error, type, msg} ->
            {:error, [PyJSON.object(type: type, loc: loc, msg: msg, input: raw)]}
        end
    end
  end

  defp absolute(path) do
    if Policy.absolute?(path),
      do: :ok,
      else: {:json, 400, %{detail: "Path must be absolute"}}
  end

  # Linux's errno numbers and glibc's messages, as `str(OSError)` shows them.
  @errno %{
    eperm: {1, "Operation not permitted"},
    enoent: {2, "No such file or directory"},
    eio: {5, "Input/output error"},
    enxio: {6, "No such device or address"},
    eacces: {13, "Permission denied"},
    ebusy: {16, "Device or resource busy"},
    eexist: {17, "File exists"},
    exdev: {18, "Invalid cross-device link"},
    enotdir: {20, "Not a directory"},
    eisdir: {21, "Is a directory"},
    einval: {22, "Invalid argument"},
    enfile: {23, "Too many open files in system"},
    emfile: {24, "Too many open files"},
    etxtbsy: {26, "Text file busy"},
    efbig: {27, "File too large"},
    enospc: {28, "No space left on device"},
    erofs: {30, "Read-only file system"},
    emlink: {31, "Too many links"},
    enametoolong: {36, "File name too long"},
    eloop: {40, "Too many levels of symbolic links"},
    edquot: {122, "Disk quota exceeded"}
  }

  @doc "`str(OSError(errno, strerror, path))`."
  def os_error(reason, path) do
    case Map.fetch(@errno, reason) do
      {:ok, {n, message}} -> "[Errno #{n}] #{message}: #{Validators.py_repr(path)}"
      :error -> "#{reason}: #{Validators.py_repr(path)}"
    end
  end
end
