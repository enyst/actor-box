defmodule ActorBox.Projects.ChannelsAPI do
  @moduledoc """
  The Python server's `channels_router.py`: `GET` and `POST
  /api/channels`, `DELETE /api/channels/{name}` and `GET
  .../{name}/artifacts`. Channels come with Projects: 404 while it is off.
  """

  alias ActorBox.PyJSON
  alias ActorBox.Projects.API, as: Projects
  alias ActorBox.Projects.{Artifacts, Channels}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.{Model, Validators}

  # _filed: every artifact of every project that is filed in some channel.
  defp filed(projects) do
    for project <- projects,
        artifact <- Artifacts.list(Object.get(project, "id")),
        Object.get(artifact, "channel") not in [nil, ""] do
      %Object{
        pairs:
          artifact.pairs ++
            [
              {"project_id", Object.get(project, "id")},
              {"project_name", Object.get(project, "name")},
              {"project_archived_at", Object.get(project, "archived_at")}
            ]
      }
    end
  end

  @doc "`list_channels`: each with how many artifacts are filed in it."
  def list do
    with :ok <- Projects.require_on() do
      names = Channels.list()

      with {:ok, projects} <- Projects.load() do
        counts =
          projects
          |> filed()
          |> Enum.frequencies_by(&Channels.fold(Object.get(&1, "channel")))

        {:json, 200,
         PyJSON.object(
           channels:
             Enum.map(names, fn name ->
               PyJSON.object(name: name, artifact_count: Map.get(counts, Channels.fold(name), 0))
             end)
         )}
      end
    end
  end

  @doc "`create_channel`: names are unique ignoring letter case."
  def create(body) do
    with :ok <- Projects.require_on(),
         {:ok, request} <- validate(body) do
      name = request |> Model.get("name") |> String.trim()

      cond do
        not Channels.valid_name?(name) ->
          {:json, 400,
           PyJSON.object(
             detail:
               "Channel names are 1 to 48 letters, digits, spaces, - and _, starting with a letter or digit"
           )}

        true ->
          case Channels.create(name) do
            {:ok, name} ->
              {:json, 201, PyJSON.object(name: name, artifact_count: 0)}

            :exists ->
              {:json, 409,
               PyJSON.object(detail: "A channel named #{Validators.py_repr(name)} exists")}
          end
      end
    end
  end

  defp validate(body) do
    case ActorBox.Requests.body("CreateChannelRequest", body) do
      {:ok, request} -> {:ok, request}
      {:errors, errors} -> ActorBox.Requests.unprocessable(errors)
      {:error, response} -> response
    end
  end

  @doc "`delete_channel`: its artifacts stay in their projects, unfiled."
  def delete(name) do
    with :ok <- Projects.require_on() do
      case Channels.delete(name) do
        nil ->
          {:json, 404, PyJSON.object(detail: "Channel not found")}

        removed ->
          with {:ok, projects} <- Projects.load() do
            for project <- projects,
                do: Artifacts.clear_channel(Object.get(project, "id"), removed)

            {:json, 200, PyJSON.object(deleted: true)}
          end
      end
    end
  end

  @doc "`list_channel_artifacts`: from every project, archived ones included."
  def artifacts(name) do
    with :ok <- Projects.require_on() do
      case Channels.find(name) do
        nil ->
          {:json, 404, PyJSON.object(detail: "Channel not found")}

        found ->
          with {:ok, projects} <- Projects.load() do
            folded = Channels.fold(found)

            filed =
              projects
              |> filed()
              |> Enum.filter(&(Channels.fold(Object.get(&1, "channel") || "") == folded))
              |> Artifacts.sort_newest()

            {:json, 200, PyJSON.object(channel: found, artifacts: filed)}
          end
      end
    end
  end
end
