defmodule ActorBox.Projects.Store do
  @moduledoc """
  `projects.json` as the Python server's `FileProjectsStore` reads and
  writes it (`openhands/agent_server/persistence/store.py`): the projects
  (`PersistedProjects`), plain JSON, in the same folder as
  `workspaces.json` (`ActorBox.Workspaces.Store.default_dir/0`).

  - `load/1` reads a missing file, and one that does not parse or validate
    (schema-version checks included), as `nil`; a file that cannot be read
    is `{:error, posix}`.
  - `update/2` holds `.projects.lock`, refuses to overwrite a file that
    exists but does not load (`{:error, :refused}`), and writes nothing when
    the function returns its input unchanged. The function may answer
    `{:refuse, response}` to change nothing and return that response.
  - The content is `model_dump(mode="json")` with `indent=2`: every field,
    `null`s included, ids as 32 hex digits (`OpenHandsUUID`).

  A project is kept as its JSON object (`ActorBox.PyJSON.Object`), the
  same shape the routes answer.
  """

  require Logger

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.{Model, Store}
  alias ActorBox.Workspaces.Store, as: Workspaces

  @version Model.constants()["projects_schema_version"]
  @uuid_fields ~w(id coordinator_conversation_id worker_agent_profile_id)

  def default_dir, do: Workspaces.default_dir()

  def path(dir), do: Path.join(dir, "projects.json")
  defp lock_path(dir), do: Path.join(dir, ".projects.lock")

  def exists?(dir), do: File.exists?(path(dir))

  @doc "`{:ok, [project]}`, `{:ok, nil}` (missing or unloadable) or `{:error, posix}`."
  def load(dir) do
    case File.read(path(dir)) do
      {:ok, bytes} ->
        case from_persisted(bytes) do
          {:ok, projects} ->
            {:ok, projects}

          {:error, reason} ->
            Logger.error("Failed to load projects (#{reason})")
            {:ok, nil}
        end

      {:error, :enoent} ->
        {:ok, nil}

      {:error, reason} ->
        Logger.error("Cannot access projects file: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp from_persisted(bytes) do
    with {:ok, data} <- decode(bytes),
         {:ok, data} <- version(data) do
      case Model.validate("PersistedProjects", data) do
        {:ok, model} -> {:ok, Enum.map(Model.get(model, "projects"), &item/1)}
        {:error, _} -> {:error, :validation}
      end
    end
  end

  defp decode(bytes) do
    case Store.decode(bytes) do
      {:ok, data} -> {:ok, data}
      {:error, _} -> {:error, :parse}
    end
  end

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

  @doc "A validated `ProjectItem` as its JSON dump."
  def item(%Model{} = model) do
    %Object{
      pairs:
        for {k, v} <- Model.dump(model, :json).pairs do
          if k in @uuid_fields and is_binary(v), do: {k, String.replace(v, "-", "")}, else: {k, v}
        end
    }
  end

  @doc """
  `FileProjectsStore.update`: `{:ok, projects}`, `{:refuse, response}`,
  `{:error, :refused}` or `{:error, posix}`.
  """
  def update(dir, fun) when is_function(fun, 1) do
    Store.with_file_lock(dir, lock_path(dir), fn ->
      case load(dir) do
        {:ok, nil} ->
          if exists?(dir) do
            Logger.error(
              "Cannot load projects from #{path(dir)}. File may be corrupted. " <>
                "Refusing to overwrite with defaults to prevent data loss."
            )

            {:error, :refused}
          else
            apply_update(dir, [], fun)
          end

        {:ok, current} ->
          apply_update(dir, current, fun)

        error ->
          error
      end
    end)
  rescue
    error in ActorBox.FileLock.OpenError -> {:error, error.reason}
  end

  defp apply_update(dir, current, fun) do
    case fun.(current) do
      {:refuse, response} -> {:refuse, response}
      ^current -> {:ok, current}
      updated -> with :ok <- save(dir, updated), do: {:ok, updated}
    end
  end

  def save(dir, projects) do
    with :ok <- Store.ensure_secure_directory(dir) do
      Store.atomic_write(
        path(dir),
        PyJSON.encode_indented!(PyJSON.object(schema_version: @version, projects: projects))
      )
    end
  end
end
