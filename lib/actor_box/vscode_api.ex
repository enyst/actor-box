defmodule ActorBox.VSCode.API do
  @moduledoc """
  `vscode_router.py`: `GET /api/vscode/url` and `/api/vscode/status`, and
  their per-conversation forms (`runtime_router.py`), whose URL folder
  defaults to the conversation's working dir.
  """

  alias ActorBox.Files.API, as: FilesAPI
  alias ActorBox.VSCode

  @disabled "VSCode is disabled in configuration. Set enable_vscode=true to enable."

  @doc "`get_vscode_url`: the query's `base_url` and `workspace_dir` (last of each)."
  def url(query, default_dir \\ "workspace") do
    if VSCode.enabled?() do
      base_url = last(query, "base_url")
      workspace_dir = last(query, "workspace_dir") || default_dir
      {:json, 200, ActorBox.PyJSON.object(url: VSCode.url(base_url, workspace_dir))}
    else
      {:server_error, 503, @disabled}
    end
  end

  @doc "`get_vscode_status`."
  def status do
    if VSCode.enabled?(),
      do: {:json, 200, ActorBox.PyJSON.object(running: VSCode.running?(), enabled: true)},
      else:
        {:json, 200,
         ActorBox.PyJSON.object(
           running: false,
           enabled: false,
           message: "VSCode is disabled in configuration"
         )}
  end

  @doc "The per-conversation routes: `kind` is `:url` or `:status`."
  def runtime(id, query_string, kind) do
    FilesAPI.runtime(id, query_string, fn -> [] end, fn working_dir ->
      case kind do
        :url -> url(ActorBox.Conversations.API.query(query_string), working_dir)
        :status -> status()
      end
    end)
  end

  defp last(query, name) do
    case for({^name, value} <- query, do: value) do
      [] -> nil
      values -> List.last(values)
    end
  end
end
