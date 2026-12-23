defmodule ActorBox.Workspaces.Store do
  @moduledoc """
  `workspaces.json` as the Python server's `FileWorkspacesStore` reads and
  writes it (`openhands/agent_server/persistence/store.py`): the GUI's saved
  workspaces and workspace parents (`PersistedWorkspaces`), plain JSON with
  no cipher.

  - The base directory is `OH_PERSISTENCE_DIR` when set, otherwise
    `.openhands` next to the configured conversations directory (Python's
    `ServerStores.workspace_dir`), not `~/.openhands`.
  - `load/1` reads a missing file, and one that does not parse or validate
    (`PersistedWorkspaces.from_persisted`, schema-version checks included),
    as `nil`; only a file that cannot be read is an error (`{:error,
    posix}`), as Python re-raises an `OSError`.
  - `update/2` holds `.workspaces.lock` (a bare `fcntl.flock`, no timeout,
    created 0600 with the directory made 0700, as `_file_lock` does),
    refuses to overwrite a file that exists but does not load (`{:error,
    :refused}`, Python's `RuntimeError`), and writes nothing when the
    function returns its input unchanged. The write is
    `ActorBox.Settings.Store`'s atomic owner-only one, the content
    `model_dump(by_alias=True, exclude_none=True)` with `indent=2`.

  The persisted value is `%{workspaces: [item], parents: [item]}`, each
  item a validated `WorkspaceItem` or `WorkspaceParentItem`
  (`ActorBox.Settings.Model`).
  """

  require Logger

  alias ActorBox.{Config, PyJSON}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.{Model, Store}

  @version Model.constants()["workspaces_schema_version"]

  @type persisted :: %{workspaces: [Model.t()], parents: [Model.t()]}

  @doc """
  The store's directory: `OH_PERSISTENCE_DIR` (as `get_user_persistence_dir`
  reads it), else `<parent of conversations_path>/.openhands`.
  """
  def default_dir(config \\ Config.current()) do
    case System.get_env("OH_PERSISTENCE_DIR") do
      dir when dir not in [nil, ""] ->
        Path.expand(dir)

      _ ->
        (config.extra["conversations_path"] || "workspace/conversations")
        |> py_sibling(".openhands")
        |> Path.absname()
    end
  end

  @doc """
  `Path(path).parent / name` as `pathlib.PurePosixPath` computes it: no
  `~` expansion, `.` and empty parts dropped, the parent of `/` is `/` and
  the parent of a single relative part is `.`. A relative result stays
  relative to the working directory, as in Python.
  """
  def py_sibling(path, name) do
    root =
      cond do
        String.starts_with?(path, "//") and not String.starts_with?(path, "///") -> "//"
        String.starts_with?(path, "/") -> "/"
        true -> ""
      end

    parts = path |> String.split("/") |> Enum.reject(&(&1 in ["", "."]))
    parent = Enum.drop(parts, -1)

    case {root, parent} do
      {"", []} -> name
      {root, parent} -> root <> Enum.join(parent ++ [name], "/")
    end
  end

  def path(dir), do: Path.join(dir, "workspaces.json")
  defp lock_path(dir), do: Path.join(dir, ".workspaces.lock")

  @doc "`PersistedWorkspaces()`: nothing saved."
  def empty, do: %{workspaces: [], parents: []}

  @doc "Whether the file exists (`Path.exists()`, a dangling link is not)."
  def exists?(dir), do: File.exists?(path(dir))

  @doc """
  `FileWorkspacesStore.load`: `{:ok, persisted}`, `{:ok, nil}` when the
  file is missing or does not load, `{:error, posix}` when it cannot be
  read.
  """
  def load(dir) do
    case File.read(path(dir)) do
      {:ok, bytes} ->
        case from_persisted(bytes) do
          {:ok, persisted} ->
            {:ok, persisted}

          {:error, reason} ->
            Logger.error("Failed to load workspaces (#{reason})")
            {:ok, nil}
        end

      {:error, :enoent} ->
        {:ok, nil}

      {:error, reason} ->
        Logger.error("Cannot access workspaces file: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # json.load, then PersistedWorkspaces.from_persisted.
  defp from_persisted(bytes) do
    with {:ok, data} <- decode(bytes),
         {:ok, data} <- version(data) do
      case Model.validate("PersistedWorkspaces", data) do
        {:ok, model} ->
          {:ok,
           %{
             workspaces: Model.get(model, "workspaces"),
             parents: Model.get(model, "workspace_parents")
           }}

        {:error, _} ->
          {:error, :validation}
      end
    end
  end

  defp decode(bytes) do
    case Store.decode(bytes) do
      {:ok, data} -> {:ok, data}
      {:error, _} -> {:error, :parse}
    end
  end

  # schema_version must be an int (a bool is one in Python) no newer than
  # supported; it is then set to the current version.
  defp version(%Object{} = data) do
    case Object.get(data, "schema_version", @version) do
      v when is_boolean(v) ->
        {:ok, Object.put(data, "schema_version", @version)}

      v when is_integer(v) and v <= @version ->
        {:ok, Object.put(data, "schema_version", @version)}

      _ ->
        {:error, :schema_version}
    end
  end

  defp version(data), do: {:ok, data}

  @doc """
  `FileWorkspacesStore.update`: under the lock, load (a missing file starts
  empty), apply `fun`, and save unless `fun` returned its input.
  `{:ok, persisted}`, `{:error, :refused}` for a file that exists but does
  not load, or `{:error, posix}`.
  """
  def update(dir, fun) when is_function(fun, 1) do
    Store.with_file_lock(dir, lock_path(dir), fn ->
      case load(dir) do
        {:ok, nil} ->
          if exists?(dir) do
            Logger.error(
              "Cannot load workspaces from #{path(dir)}. File may be corrupted. " <>
                "Refusing to overwrite with defaults to prevent data loss."
            )

            {:error, :refused}
          else
            apply_update(dir, empty(), fun)
          end

        {:ok, current} ->
          apply_update(dir, current, fun)

        error ->
          error
      end
    end)
  rescue
    # `_file_lock`'s os.open: an OSError like any other.
    error in ActorBox.FileLock.OpenError -> {:error, error.reason}
  end

  defp apply_update(dir, current, fun) do
    case fun.(current) do
      ^current ->
        {:ok, current}

      updated ->
        with :ok <- save(dir, updated), do: {:ok, updated}
    end
  end

  @doc "`FileWorkspacesStore.save`: the secure directory, then an atomic write."
  def save(dir, persisted) do
    with :ok <- Store.ensure_secure_directory(dir) do
      Store.atomic_write(path(dir), PyJSON.encode_indented!(dump(persisted)))
    end
  end

  @doc "`model_dump(mode=\"json\", by_alias=True, exclude_none=True)`."
  def dump(persisted) do
    PyJSON.object(
      schema_version: @version,
      workspaces: Enum.map(persisted.workspaces, &item/1),
      workspaceParents: Enum.map(persisted.parents, &item/1)
    )
  end

  @doc "A `WorkspaceItem` or `WorkspaceParentItem` by alias, `None` left out."
  def item(%Model{name: name, fields: fields}) do
    aliases = Model.meta(name).aliases
    %Object{pairs: for({f, v} <- fields, v != nil, do: {Map.get(aliases, f, f), v})}
  end
end
