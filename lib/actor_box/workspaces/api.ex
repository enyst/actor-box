defmodule ActorBox.Workspaces.API do
  @moduledoc """
  The Python server's `workspaces_router.py`: the GUI's saved workspaces and
  workspace parents under `/api/workspaces`, with the same statuses, bodies
  and errors.

  - `GET` lists both (`workspaceParents` by its alias, an unset `parentPath`
    left out); a file that exists but does not load is a 409 rather than an
    empty list.
  - `POST` appends, skipping a `path` already saved or already earlier in
    the same body, and answers the whole list; `DELETE ?path=` removes one
    (404 when no entry has that path). Neither writes when nothing changes.
  - Domain errors answer as the server's handler does: `Conflict` 409 and
    `NotFound` 404 with the detail, `OperationFailed` (an `OSError`) a 500
    showing `"500: <detail>"`.
  """

  require Logger

  alias ActorBox.{PyJSON, Requests}
  alias ActorBox.Settings.Model
  alias ActorBox.Workspaces.Store

  @corrupted "Workspaces file is corrupted"

  defp dir, do: Store.default_dir()

  ## GET /api/workspaces

  @doc "`list_workspaces`."
  def list do
    dir = dir()

    case Store.load(dir) do
      {:ok, nil} ->
        if Store.exists?(dir),
          do: {:json, 409, %{detail: @corrupted}},
          else: response(Store.empty())

      {:ok, persisted} ->
        response(persisted)

      {:error, _} ->
        Logger.error("Workspaces list failed - file I/O error")
        {:server_error, 500, "Failed to read workspaces"}
    end
  end

  ## POST /api/workspaces

  @doc "`add_workspaces`: idempotent, deduplicated by `path`."
  def add(body) do
    with {:ok, request} <- validate("AddWorkspacesRequest", body) do
      Model.get(request, "workspaces")
      |> append(:workspaces, "Workspaces add", "Failed to save workspaces")
    end
  end

  ## POST /api/workspaces/parents

  @doc "`add_workspace_parents`: idempotent, deduplicated by `path`."
  def add_parents(body) do
    with {:ok, request} <- validate("AddWorkspaceParentsRequest", body) do
      Model.get(request, "parents")
      |> append(:parents, "Workspace parents add", "Failed to save workspaces")
    end
  end

  defp append(items, key, what, failed) do
    result =
      Store.update(dir(), fn current ->
        {_, new} =
          Enum.reduce(items, {MapSet.new(current[key], &path/1), []}, fn item, {seen, acc} ->
            if MapSet.member?(seen, path(item)),
              do: {seen, acc},
              else: {MapSet.put(seen, path(item)), [item | acc]}
          end)

        if new == [],
          do: current,
          else: Map.put(current, key, current[key] ++ Enum.reverse(new))
      end)

    case result do
      {:ok, persisted} -> response(persisted)
      error -> failure(error, what, failed)
    end
  end

  ## DELETE /api/workspaces, DELETE /api/workspaces/parents

  @doc "`delete_workspace`."
  def delete(query_string),
    do: remove(query_string, :workspaces, "Workspace", "Workspaces delete")

  @doc "`delete_workspace_parent`."
  def delete_parent(query_string),
    do: remove(query_string, :parents, "Workspace parent", "Workspace parents delete")

  defp remove(query_string, key, noun, what) do
    case query(query_string, "path") do
      nil ->
        Requests.unprocessable([
          PyJSON.object(
            type: "missing",
            loc: ["query", "path"],
            msg: "Field required",
            input: nil
          )
        ])

      target ->
        # Python's `nonlocal removed`: the update function runs in this
        # process, under the lock.
        flag = {__MODULE__, :removed}
        Process.put(flag, false)

        result =
          Store.update(dir(), fn current ->
            remaining = Enum.reject(current[key], &(path(&1) == target))

            if length(remaining) == length(current[key]) do
              current
            else
              Process.put(flag, true)
              Map.put(current, key, remaining)
            end
          end)

        removed = Process.delete(flag)

        case result do
          {:ok, _} when removed -> {:json, 200, PyJSON.object(deleted: true)}
          {:ok, _} -> {:json, 404, %{detail: "#{noun} not found"}}
          error -> failure(error, what, "Failed to update workspaces")
        end
    end
  end

  defp failure({:error, :refused}, what, _failed) do
    Logger.error("#{what} blocked: workspaces file is corrupted")
    {:json, 409, %{detail: @corrupted}}
  end

  defp failure({:error, _posix}, what, failed) do
    Logger.error("#{what} failed - file I/O error")
    {:server_error, 500, failed}
  end

  ## Helpers

  defp validate(name, body) do
    case Requests.body(name, body) do
      {:ok, request} -> {:ok, request}
      {:errors, errors} -> {:error, Requests.unprocessable(errors)}
      {:error, response} -> {:error, response}
    end
  end

  defp path(item), do: Model.get(item, "path")

  defp response(persisted) do
    {:json, 200,
     PyJSON.object(
       workspaces: Enum.map(persisted.workspaces, &Store.item/1),
       workspaceParents: Enum.map(persisted.parents, &Store.item/1)
     )}
  end

  # Starlette's query parameters: parse_qsl(keep_blank_values=True), text
  # decoded with errors="replace", the last of a repeated name winning.
  defp query(query_string, name) do
    query_string
    |> URI.query_decoder(:www_form)
    |> Enum.reduce(nil, fn {k, v}, found ->
      if String.replace_invalid(k) == name, do: String.replace_invalid(v), else: found
    end)
  end
end
