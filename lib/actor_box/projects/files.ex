defmodule ActorBox.Projects.Files do
  @moduledoc """
  Where a project keeps its own files (`project_files_dir` and
  `project_files_lock` in the Python server's `project_artifacts.py`):
  `<persistence_dir>/projects/<project id hex>/`, with artifacts, comments
  and memory inside, and one lock file per project in
  `projects/.locks/<hex>.lock`, outside the project's folder so deleting
  the project does not remove a lock another process waits on.
  """

  alias ActorBox.Projects.Store

  @doc "The folder that holds every file of one project."
  def dir(hex), do: Path.join([Store.default_dir(), "projects", hex])

  @doc "The project's lock file."
  def lock_path(hex), do: Path.join([Store.default_dir(), "projects", ".locks", hex <> ".lock"])

  @doc """
  Runs `fun` holding the project's files lock: the same `flock` Python
  takes, so the two servers exclude each other on a shared folder.
  """
  def with_lock(hex, fun) do
    lock = lock_path(hex)

    case ActorBox.Settings.Store.with_file_lock(Path.dirname(lock), lock, fun) do
      {:error, reason} when is_atom(reason) -> raise File.Error, reason: reason, path: lock
      result -> result
    end
  end
end
