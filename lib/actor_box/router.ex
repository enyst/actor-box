defmodule ActorBox.Router do
  @moduledoc """
  HTTP and WebSocket entry point.

  Every request is matched against the Python server's route table
  (`ActorBox.Contract`), so unknown paths answer 404 and wrong methods 405
  exactly as there. `/api` routes then authenticate (`ActorBox.Auth`) and
  check the caller's role (`ActorBox.Access`) before their handler runs. A
  route that is in the contract but not ported yet answers 501 with a plain
  sentence, never a silent 404.
  """
  @behaviour Plug
  import Plug.Conn

  alias ActorBox.{Access, Auth, Body, Config, Contract, Init, PyJSON, Static, Wire}
  alias ActorBox.Bash.API, as: BashAPI
  alias ActorBox.Conversations.API, as: ConversationsAPI
  alias ActorBox.Conversations.{Events, Lifecycle}
  alias ActorBox.Files.API, as: FilesAPI
  alias ActorBox.Files.Form
  alias ActorBox.LLM.{ConnectionsAPI, Subscription}
  alias ActorBox.Projects.API, as: ProjectsAPI
  alias ActorBox.Projects.MemoryAPI, as: ProjectsMemoryAPI
  alias ActorBox.Projects.ArtifactsAPI, as: ProjectsArtifactsAPI
  alias ActorBox.Profiles.API, as: ProfilesAPI
  alias ActorBox.Profiles.{AgentAPI, MetaAPI}
  alias ActorBox.Settings.API, as: SettingsAPI
  alias ActorBox.Skills.API, as: SkillsAPI
  alias ActorBox.Plugins.API, as: PluginsAPI
  alias ActorBox.Sockets.Socket
  alias ActorBox.Workspaces.API, as: WorkspacesAPI

  # FastAPI sets no limit; this bounds memory for one request.
  @max_body 64 * 1024 * 1024

  @external_resource "priv/contract/openapi.json"
  @openapi File.read!("priv/contract/openapi.json")
  @version @openapi |> JSON.decode!() |> get_in(["info", "version"])

  # With static files mounted, Python's `/` is `root_redirect` instead of
  # `get_server_info`, and the document says so; the rest is unchanged.
  @external_resource "priv/contract/openapi_root_redirect.json"
  @root_info ~s("/":{"get":{"tags":["Server Details"],"summary":"Get Server Info","operationId":"get_server_info__get","responses":{"200":{"description":"Successful Response","content":{"application/json":{"schema":{"$ref":"#/components/schemas/ServerInfo"}}}}}}})
  @openapi_static (case :binary.matches(@openapi, @root_info) do
                     [_] ->
                       String.replace(
                         @openapi,
                         @root_info,
                         ~s("/":) <> File.read!("priv/contract/openapi_root_redirect.json")
                       )
                   end)

  # Handlers ported so far, by route. Each takes the conn and path params.
  @handlers %{
    {"GET", "/alive"} => :alive,
    {"GET", "/health"} => :alive,
    {"GET", "/ready"} => :ready,
    {"GET", "/server_info"} => :server_info,
    {"GET", "/"} => :root,
    {"GET", "/openapi.json"} => :openapi,
    {"HEAD", "/openapi.json"} => :openapi,
    {"GET", "/api/conversations/search"} => :conversation_search,
    {"GET", "/api/conversations/count"} => :conversation_count,
    {"GET", "/api/conversations"} => :conversation_batch,
    {"GET", "/api/conversations/{conversation_id}"} => :conversation_get,
    {"POST", "/api/conversations"} => :conversation_create,
    {"PATCH", "/api/conversations/{conversation_id}"} => :conversation_update,
    {"DELETE", "/api/conversations/{conversation_id}"} => :conversation_delete,
    {"POST", "/api/conversations/{conversation_id}/archive"} => :conversation_archive,
    {"GET", "/api/conversations/{conversation_id}/agent_final_response"} =>
      :conversation_final_response,
    {"GET", "/api/conversations/{conversation_id}/events/search"} => :events_search,
    {"GET", "/api/conversations/{conversation_id}/events/count"} => :events_count,
    {"GET", "/api/conversations/{conversation_id}/events/{event_id}"} => :event_get,
    {"GET", "/api/conversations/{conversation_id}/events"} => :events_batch,
    {"POST", "/api/conversations/{conversation_id}/events/batch"} => :events_batch,
    {"POST", "/api/conversations/{conversation_id}/events"} => :send_message,
    {"POST", "/api/conversations/{conversation_id}/run"} => :conversation_run,
    {"POST", "/api/conversations/{conversation_id}/events/respond_to_confirmation"} =>
      :respond_to_confirmation,
    {"POST", "/api/conversations/{conversation_id}/confirmation_policy"} => :confirmation_policy,
    {"POST", "/api/conversations/{conversation_id}/security_analyzer"} => :security_analyzer,
    {"POST", "/api/conversations/{conversation_id}/switch_llm"} => :switch_llm,
    {"POST", "/api/conversations/{conversation_id}/switch_profile"} => :switch_profile,
    {"POST", "/api/conversations/{conversation_id}/switch_reasoning_effort"} =>
      :switch_reasoning_effort,
    {"POST", "/api/conversations/{conversation_id}/ask_user/answer"} => :ask_user_answer,
    {"POST", "/api/conversations/{conversation_id}/reactions"} => :react,
    {"POST", "/api/hooks"} => :hooks,
    {"POST", "/api/conversations/{conversation_id}/goal"} => :goal_start,
    {"POST", "/api/conversations/{conversation_id}/goal/stop"} => :goal_stop,
    {"POST", "/api/conversations/{conversation_id}/goal/resume"} => :goal_resume,
    {"GET", "/api/conversations/{conversation_id}/model_router"} => :model_router_get,
    {"POST", "/api/conversations/{conversation_id}/secrets"} => :conversation_secrets,
    {"POST", "/api/conversations/{conversation_id}/mcp"} => :conversation_mcp,
    {"POST", "/api/conversations/{conversation_id}/condense"} => :conversation_condense,
    {"POST", "/api/conversations/{conversation_id}/children"} => :conversation_children,
    {"POST", "/api/conversations/{conversation_id}/fork"} => :fork_conversation,
    {"PATCH", "/api/conversations/{conversation_id}/model_router"} => :model_router_update,
    {"POST", "/api/conversations/{conversation_id}/model_router/routes"} => :model_router_route,
    {"POST", "/api/conversations/{conversation_id}/pause"} => :conversation_pause,
    {"POST", "/api/conversations/{conversation_id}/interrupt"} => :conversation_interrupt,
    {"POST", "/api/auth/workspace-session"} => :workspace_session_mint,
    {"DELETE", "/api/auth/workspace-session"} => :workspace_session_clear,
    {"GET", "/api/settings"} => :settings_get,
    {"PATCH", "/api/settings"} => :settings_patch,
    {"GET", "/api/settings/agent-schema"} => :settings_agent_schema,
    {"GET", "/api/settings/conversation-schema"} => :settings_conversation_schema,
    {"POST", "/api/settings/mcp/{settings_key}"} => :mcp_create,
    {"PATCH", "/api/settings/mcp/{settings_key}"} => :mcp_patch,
    {"DELETE", "/api/settings/mcp/{settings_key}"} => :mcp_delete,
    {"POST", "/api/mcp/test"} => :mcp_test,
    {"GET", "/api/git/changes"} => :git_changes,
    {"GET", "/api/inbox"} => :inbox,
    {"GET", "/api/projects"} => :projects_list,
    {"GET", "/api/projects/summaries"} => :projects_summaries,
    {"POST", "/api/projects"} => :projects_create,
    {"GET", "/api/projects/{project_id}"} => :project_get,
    {"PATCH", "/api/projects/{project_id}"} => :project_patch,
    {"DELETE", "/api/projects/{project_id}"} => :project_delete,
    {"POST", "/api/projects/{project_id}/archive"} => :project_archive,
    {"GET", "/api/projects/{project_id}/conversations"} => :project_conversations,
    {"GET", "/api/projects/{project_id}/usage"} => :project_usage,
    {"DELETE", "/api/projects/{project_id}/conversations/{conversation_id}"} =>
      :project_remove_member,
    {"POST", "/api/projects/{project_id}/conversations/{conversation_id}/resolve"} =>
      :project_resolve,
    {"POST", "/api/projects/{project_id}/conversations/{conversation_id}/reopen"} =>
      :project_reopen,
    {"GET", "/api/projects/{project_id}/conversations/{conversation_id}/messages"} =>
      :project_transcript,
    {"GET", "/api/projects/{project_id}/memory"} => :project_memory_list,
    {"GET", "/api/projects/{project_id}/memory/{name}"} => :project_memory_get,
    {"PUT", "/api/projects/{project_id}/memory/{name}"} => :project_memory_put,
    {"DELETE", "/api/projects/{project_id}/memory/{name}"} => :project_memory_delete,
    {"GET", "/api/projects/{project_id}/artifacts"} => :project_artifacts,
    {"POST", "/api/projects/{project_id}/artifacts"} => :project_artifact_upload,
    {"POST", "/api/projects/{project_id}/artifacts/from-conversation"} =>
      :project_artifact_from_conversation,
    {"GET", "/api/projects/{project_id}/artifacts/{name}"} => :project_artifact_download,
    {"DELETE", "/api/projects/{project_id}/artifacts/{name}"} => :project_artifact_delete,
    {"GET", "/api/projects/{project_id}/artifacts/{name}/versions"} => :project_artifact_versions,
    {"GET", "/api/projects/{project_id}/artifacts/{name}/versions/{version}"} =>
      :project_artifact_version,
    {"PUT", "/api/projects/{project_id}/artifacts/{name}/channel"} => :project_artifact_channel,
    {"GET", "/api/projects/{project_id}/artifacts/{name}/comments"} => :project_artifact_comments,
    {"POST", "/api/projects/{project_id}/artifacts/{name}/comments"} => :project_artifact_comment,
    {"POST", "/api/projects/{project_id}/artifacts/{name}/comments/{comment_id}/resolve"} =>
      :project_artifact_comment_resolve,
    {"POST", "/api/projects/{project_id}/artifacts/{name}/comments/{comment_id}/reopen"} =>
      :project_artifact_comment_reopen,
    {"GET", "/api/channels"} => :channels_list,
    {"POST", "/api/channels"} => :channel_create,
    {"DELETE", "/api/channels/{name}"} => :channel_delete,
    {"GET", "/api/channels/{name}/artifacts"} => :channel_artifacts,
    {"POST", "/api/inbox/{conversation_id}/resolve"} => :inbox_resolve,
    {"POST", "/api/inbox/{conversation_id}/reopen"} => :inbox_reopen,
    {"GET", "/api/vscode/url"} => :vscode_url,
    {"GET", "/api/vscode/status"} => :vscode_status,
    {"GET", "/api/conversations/{runtime_conversation_id}/vscode/url"} => :runtime_vscode_url,
    {"GET", "/api/conversations/{runtime_conversation_id}/vscode/status"} =>
      :runtime_vscode_status,
    {"GET", "/api/git/diff"} => :git_diff,
    {"GET", "/api/git/commits"} => :git_commits,
    {"GET", "/api/git/commits/{sha}/changes"} => :git_commit_changes,
    {"GET", "/api/conversations/{runtime_conversation_id}/git/changes"} => :runtime_git_changes,
    {"GET", "/api/conversations/{runtime_conversation_id}/git/diff"} => :runtime_git_diff,
    {"GET", "/api/conversations/{runtime_conversation_id}/git/commits"} => :runtime_git_commits,
    {"GET", "/api/conversations/{runtime_conversation_id}/git/commits/{sha}/changes"} =>
      :runtime_git_commit_changes,
    {"GET", "/api/settings/secrets"} => :secrets_list,
    {"PUT", "/api/settings/secrets"} => :secret_put,
    {"GET", "/api/settings/secrets/{name}"} => :secret_get,
    {"DELETE", "/api/settings/secrets/{name}"} => :secret_delete,
    {"GET", "/api/settings/experimental"} => :experimental_list,
    {"PATCH", "/api/settings/experimental/{key}"} => :experimental_update,
    {"GET", "/api/settings/intelligent-ui"} => :intelligent_ui_get,
    {"PATCH", "/api/settings/intelligent-ui"} => :intelligent_ui_update,
    {"POST", "/api/settings/intelligent-ui/test"} => :intelligent_ui_test,
    {"POST", "/api/conversations/{conversation_id}/suggested-replies"} => :suggested_replies,
    {"GET", "/api/llm/providers"} => :llm_providers,
    {"GET", "/api/llm/models"} => :llm_models,
    {"GET", "/api/llm/models/verified"} => :llm_verified,
    {"GET", "/api/llm/subscription/openai/models"} => :subscription_models,
    {"GET", "/api/llm/subscription/openai/status"} => :subscription_status,
    {"POST", "/api/llm/subscription/openai/device/start"} => :subscription_start,
    {"POST", "/api/llm/subscription/openai/device/poll"} => :subscription_poll,
    {"POST", "/api/llm/subscription/openai/logout"} => :subscription_logout,
    {"GET", "/api/llm/provider-connections"} => :connections_list,
    {"POST", "/api/llm/provider-connections"} => :connection_create,
    {"PATCH", "/api/llm/provider-connections/{connection_id}"} => :connection_update,
    {"DELETE", "/api/llm/provider-connections/{connection_id}"} => :connection_delete,
    {"GET", "/api/profiles"} => :profiles_list,
    {"GET", "/api/profiles/{name}"} => :profile_get,
    {"POST", "/api/profiles/{name}"} => :profile_save,
    {"POST", "/api/profiles/{name}/validate"} => :profile_validate,
    {"DELETE", "/api/profiles/{name}"} => :profile_delete,
    {"POST", "/api/profiles/{name}/rename"} => :profile_rename,
    {"POST", "/api/profiles/{name}/activate"} => :profile_activate,
    {"GET", "/api/agent-profiles"} => :agent_profiles_list,
    {"GET", "/api/agent-profiles/{name}"} => :agent_profile_get,
    {"POST", "/api/agent-profiles/{name}"} => :agent_profile_save,
    {"DELETE", "/api/agent-profiles/{name}"} => :agent_profile_delete,
    {"POST", "/api/agent-profiles/{name}/rename"} => :agent_profile_rename,
    {"POST", "/api/agent-profiles/{profile_id}/activate"} => :agent_profile_activate,
    {"POST", "/api/agent-profiles/{name}/materialize"} => :agent_profile_materialize,
    {"GET", "/api/meta-profiles"} => :meta_profiles_list,
    {"GET", "/api/meta-profiles/{name}"} => :meta_profile_get,
    {"POST", "/api/meta-profiles/{name}"} => :meta_profile_save,
    {"DELETE", "/api/meta-profiles/{name}"} => :meta_profile_delete,
    {"POST", "/api/meta-profiles/{name}/activate"} => :meta_profile_activate,
    {"GET", "/api/workspaces"} => :workspaces_list,
    {"POST", "/api/workspaces"} => :workspaces_add,
    {"DELETE", "/api/workspaces"} => :workspace_delete,
    {"POST", "/api/workspaces/parents"} => :workspace_parents_add,
    {"DELETE", "/api/workspaces/parents"} => :workspace_parent_delete,
    {"GET", "/api/file/home"} => :file_home,
    {"GET", "/api/file/search_subdirs"} => :file_search_subdirs,
    {"POST", "/api/file/upload"} => :file_upload,
    {"GET", "/api/file/download"} => :file_download,
    {"POST", "/api/file/create_directory"} => :file_create_directory,
    {"GET", "/api/file/download-trajectory/{conversation_id}"} => :file_trajectory,
    {"GET", "/api/file/archive"} => :file_archive,
    {"POST", "/api/conversations/{runtime_conversation_id}/file/upload"} => :runtime_file_upload,
    {"GET", "/api/conversations/{runtime_conversation_id}/file/download"} =>
      :runtime_file_download,
    {"POST", "/api/conversations/{runtime_conversation_id}/file/create_directory"} =>
      :runtime_file_create_directory,
    {"GET",
     "/api/conversations/{runtime_conversation_id}/file/download-trajectory/{conversation_id}"} =>
      :runtime_file_trajectory,
    {"GET", "/api/conversations/{runtime_conversation_id}/file/archive"} => :file_archive,
    {"GET", "/api/bash/bash_events/search"} => :bash_search,
    {"GET", "/api/conversations/{runtime_conversation_id}/bash/bash_events/search"} =>
      :bash_search,
    {"GET", "/api/bash/bash_events/{event_id}"} => :bash_get,
    {"GET", "/api/conversations/{runtime_conversation_id}/bash/bash_events/{event_id}"} =>
      :bash_get,
    {"GET", "/api/bash/bash_events/"} => :bash_batch,
    {"GET", "/api/conversations/{runtime_conversation_id}/bash/bash_events/"} => :bash_batch,
    {"POST", "/api/bash/start_bash_command"} => :bash_start,
    {"POST", "/api/conversations/{runtime_conversation_id}/bash/start_bash_command"} =>
      :bash_start,
    {"POST", "/api/bash/execute_bash_command"} => :bash_execute,
    {"POST", "/api/conversations/{runtime_conversation_id}/bash/execute_bash_command"} =>
      :bash_execute,
    {"DELETE", "/api/bash/bash_events"} => :bash_clear,
    {"DELETE", "/api/conversations/{runtime_conversation_id}/bash/bash_events"} => :bash_clear,
    {"POST", "/api/skills"} => :skills_load,
    {"GET", "/api/skills/catalog"} => :skills_catalog,
    {"POST", "/api/skills/sync"} => :skills_sync,
    {"POST", "/api/skills/install"} => :skills_install,
    {"GET", "/api/skills/installed"} => :skills_installed,
    {"GET", "/api/skills/installed/{skill_name}"} => :skills_get,
    {"PATCH", "/api/skills/installed/{skill_name}"} => :skills_set_enabled,
    {"DELETE", "/api/skills/installed/{skill_name}"} => :skills_uninstall,
    {"POST", "/api/skills/installed/{skill_name}/refresh"} => :skills_refresh,
    {"GET", "/api/skills/marketplace"} => :skills_marketplace,
    {"POST", "/api/plugins"} => :plugins_load,
    {"POST", "/api/plugins/install"} => :plugins_install,
    {"GET", "/api/plugins/installed"} => :plugins_installed,
    {"GET", "/api/plugins/installed/{plugin_name}"} => :plugins_get,
    {"PATCH", "/api/plugins/installed/{plugin_name}"} => :plugins_set_enabled,
    {"DELETE", "/api/plugins/installed/{plugin_name}"} => :plugins_uninstall,
    {"POST", "/api/plugins/installed/{plugin_name}/refresh"} => :plugins_refresh,
    {"GET", "/api/plugins/marketplace"} => :plugins_marketplace,
    {"POST", "/api/bash/bash_commands/{command_id}/stop"} => :bash_stop,
    {"POST", "/api/conversations/{runtime_conversation_id}/bash/bash_commands/{command_id}/stop"} =>
      :bash_stop
  }

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    path = Contract.decode_path(conn.request_path)
    route_path = route_path(path, Config.root_path(Config.current()))
    # Plug's default; the Python server sends no cache-control.
    conn = delete_resp_header(conn, "cache-control")
    conn = ActorBox.CORS.handle(conn, route_path)
    if conn.halted, do: conn, else: route(conn, path, route_path)
  end

  # The path routes match against: the request path without the root path
  # taken from OH_WEB_URL, as Starlette's get_route_path does. A request
  # outside the root path is matched as it is.
  defp route_path(path, ""), do: path
  defp route_path(path, root) when path == root, do: ""

  defp route_path(path, root) do
    size = byte_size(root)

    case path do
      <<^root::binary-size(^size), "/", _::binary>> ->
        binary_part(path, size, byte_size(path) - size)

      _ ->
        path
    end
  end

  defp route(conn, path, route_path) do
    method = if websocket_upgrade?(conn), do: "WS", else: conn.method

    case static_path(method, route_path) do
      nil -> route_contract(conn, method, path, route_path)
      sub_path -> Static.serve(conn, sub_path)
    end
  end

  # The `/static` mount (`static_files_path`), which no API route overlaps.
  defp static_path("WS", _route_path), do: nil

  defp static_path(_method, "/static/" <> _ = route_path) do
    if Static.directory(), do: binary_part(route_path, 7, byte_size(route_path) - 7)
  end

  defp static_path(_method, _route_path), do: nil

  defp route_contract(conn, method, path, route_path) do
    case Contract.match(method, route_path) do
      {:ok, %{method: "WS"} = route, params} ->
        upgrade(conn, route, params)

      {:ok, route, params} ->
        with {:ok, conn} <- read_json_body(conn, route),
             {:ok, conn} <- read_form_body(conn, route),
             :ok <- gate(route) do
          try do
            conn |> fetch_query_params() |> dispatch(route, params)
          after
            Form.cleanup(conn.private[:form])
          end
        else
          {:respond, status, body} -> json(conn, status, body)
          {:closed, detail} -> server_error(conn, 503, detail)
        end

      {:method_not_allowed, allowed} ->
        conn
        |> put_resp_header("allow", Enum.join(allowed, ", "))
        |> json(405, %{detail: "Method Not Allowed"})

      :not_found ->
        redirect_slash(conn, method, path, route_path) || json(conn, 404, %{detail: "Not Found"})
    end
  end

  # Starlette's redirect_slashes: a path that matches only with the trailing
  # slash added or removed is redirected (307) there.
  # The location is built from the decoded path and quoted again the way
  # RedirectResponse quotes it, so "%" passes through unchanged.
  @location_safe ~c":/%#?=@[]!$&'()*+,;"

  defp redirect_slash(_conn, "WS", _path, _route_path), do: nil
  defp redirect_slash(_conn, _method, _path, "/"), do: nil

  defp redirect_slash(conn, method, path, route_path) do
    toggled = toggle_slash(route_path)

    if Contract.match(method, toggled) != :not_found or static_path(method, toggled) do
      query = if conn.query_string == "", do: "", else: "?" <> conn.query_string
      url = "#{conn.scheme}://#{authority(conn)}#{toggle_slash(path)}#{query}"
      location = URI.encode(url, &(URI.char_unreserved?(&1) or &1 in @location_safe))

      conn
      |> put_resp_header("location", location)
      |> send_resp(307, "")
    end
  end

  # Starlette's URL(scope=...): a well-formed Host header is used as sent,
  # port included; otherwise the host and port the request arrived on.
  @host_header ~r/\A(?:[a-z0-9.-]+|\[[a-f0-9]*:[a-f0-9.:]+\])(?::[0-9]+)?\z/i

  defp authority(conn) do
    case get_req_header(conn, "host") do
      [host] -> if Regex.match?(@host_header, host), do: host, else: server_authority(conn)
      _ -> server_authority(conn)
    end
  end

  defp server_authority(%{scheme: :http, port: 80} = conn), do: conn.host
  defp server_authority(%{scheme: :https, port: 443} = conn), do: conn.host
  defp server_authority(conn), do: "#{conn.host}:#{conn.port}"

  defp toggle_slash(path) do
    if String.ends_with?(path, "/"), do: String.trim_trailing(path, "/"), else: path <> "/"
  end

  # FastAPI reads a JSON body before any dependency runs, so invalid JSON
  # is a 422 (or a 400) even without credentials or on a dormant server.
  defp read_json_body(conn, %{body: %{media: "application/json"}}) do
    {bytes, conn} = read_all(conn, [])
    content_type = conn |> get_req_header("content-type") |> List.first()

    case Body.read(bytes, content_type) do
      {:ok, parsed} -> {:ok, put_private(conn, :body, parsed)}
      {:error, status, body} -> {:respond, status, body}
    end
  end

  defp read_json_body(conn, _route), do: {:ok, conn}

  # A form body is read before authentication too (Starlette's
  # `request.form()`); a body it cannot parse is a 400.
  defp read_form_body(conn, %{body: %{media: "multipart/form-data"}}) do
    case Form.read(conn) do
      {:ok, items, conn} -> {:ok, put_private(conn, :form, items)}
      {:error, detail, _conn} -> {:respond, 400, %{detail: detail}}
    end
  end

  defp read_form_body(conn, _route), do: {:ok, conn}

  defp read_all(conn, acc) do
    case Plug.Conn.read_body(conn, length: @max_body) do
      {:ok, chunk, conn} -> {IO.iodata_to_binary([acc, chunk]), conn}
      {:more, chunk, conn} -> read_all(conn, [acc, chunk])
    end
  end

  # The deferred-init gate (`require_initialized`): after the body, before
  # authentication.
  defp gate(route) do
    if Contract.gated?(route) and not Init.open?(),
      do:
        {:closed,
         "server is in deferred-init state '#{Init.status().state}'; call POST /api/init first"},
      else: :ok
  end

  defp dispatch(conn, %{path: "/api/init", method: "GET"}, _params) do
    case Init.status() do
      nil -> not_deferred(conn)
      status -> json(conn, 200, PyJSON.object(state: status.state, error: status.error))
    end
  end

  # The init key is checked first, then that the server is deferred, then
  # the body, as FastAPI orders the route's dependencies.
  defp dispatch(conn, %{path: "/api/init", method: "POST"}, _params) do
    with :ok <- check_init_key(conn),
         :ok <- if(Init.status(), do: :ok, else: :not_deferred),
         {:ok, request} <- Body.validate("InitRequest", conn.private[:body]),
         {:ok, status} <- Init.initialize(request) do
      json(conn, 200, PyJSON.object(state: status.state, error: status.error))
    else
      :unauthorized ->
        json(conn, 401, %{detail: "Unauthorized"})

      :not_deferred ->
        not_deferred(conn)

      {:error, status, detail} when status >= 500 and is_binary(detail) ->
        server_error(conn, status, detail)

      {:error, status, body} when is_binary(body) ->
        json(conn, status, %{detail: body})

      {:error, status, body} ->
        json(conn, status, body)
    end
  end

  defp dispatch(conn, %{path: "/api/" <> _} = route, params) do
    config = Config.current()
    key = conn |> get_req_header("x-session-api-key") |> List.first()

    request = %{
      route: route,
      params: params,
      expose_secrets:
        conn |> get_req_header("x-expose-secrets") |> Enum.any?(&(String.trim(&1) != ""))
    }

    with {:ok, principal} <-
           Auth.authenticate(config, [key], Auth.bearer_token(conn), allow_read: true),
         {:ok, principal} <- Auth.with_on_behalf_of(principal, conn.req_headers),
         :ok <- Access.authorize(config, principal, Map.put(request, :headers, conn.req_headers)) do
      conn |> put_private(:principal, principal) |> handle(route, params)
    else
      :error ->
        json(conn, 401, %{detail: "Unauthorized"})

      {:error, :forbidden, detail} ->
        json(conn, 403, %{detail: detail})

      {:error, :unprocessable, detail} ->
        json(conn, 422, %{detail: detail})

      {:error, :forbidden} ->
        json(conn, 403, %{detail: "This needs write access"})

      {:error, :unavailable} ->
        json(conn, 503, %{detail: "The write could not be logged, so it was refused"})
    end
  end

  defp dispatch(conn, route, params), do: handle(conn, route, params)

  defp not_deferred(conn) do
    json(conn, 404, %{
      detail:
        "server is not running with deferred_init=True; the /api/init endpoint is not available"
    })
  end

  # `check_init_api_key`: a token with the init scope, or the running
  # server's secret key in X-Init-API-Key; open only when no key is
  # configured at all.
  defp check_init_key(conn) do
    config = Config.current()
    bearer = Auth.bearer_token(conn)
    header = conn |> get_req_header("x-init-api-key") |> List.first()

    token_ok? =
      bearer != nil and config.auth_public_keys != [] and
        match?({:ok, _}, Auth.authenticate(config, [], bearer, scope: "init"))

    cond do
      token_ok? ->
        :ok

      config.secret_key == nil and (config.secret_key_was_blank or config.auth_public_keys != []) ->
        :unauthorized

      config.secret_key == nil ->
        :ok

      is_binary(header) and Plug.Crypto.secure_compare(header, config.secret_key) ->
        :ok

      true ->
        :unauthorized
    end
  end

  defp handle(conn, route, params) do
    case Map.fetch(@handlers, {route.method, route.path}) do
      {:ok, handler} ->
        try do
          apply_handler(handler, conn, params)
        rescue
          # A store's LockTimeout (a Busy domain error): 503 with its message.
          error in ActorBox.FileLock.Busy ->
            server_error(conn, 503, error.message)

          # The lock file's OSError, which no route catches.
          error in ActorBox.FileLock.OpenError ->
            render(conn, {:unhandled, error.message})

          # An exception a Python route does not catch (a corrupted file, an OSError).
          error in [ActorBox.Unhandled, File.Error] ->
            render(conn, {:unhandled, Exception.message(error)})
        end

      :error ->
        json(conn, 501, %{
          detail: "Not implemented in actor-box yet: #{route.method} #{route.path}"
        })
    end
  end

  defp apply_handler(:alive, conn, _params), do: json(conn, 200, %{status: "ok"})
  defp apply_handler(:ready, conn, _params), do: json(conn, 200, %{status: "ready"})

  defp apply_handler(:root, conn, params) do
    if Static.directory(),
      do: Static.root_redirect(conn),
      else: apply_handler(:server_info, conn, params)
  end

  defp apply_handler(:server_info, conn, _params), do: json(conn, 200, server_info())

  defp apply_handler(:conversation_search, conn, _params),
    do: render(conn, ConversationsAPI.search(conn.query_string, conn.private.principal))

  defp apply_handler(:conversation_count, conn, _params),
    do: render(conn, ConversationsAPI.count(conn.query_string))

  defp apply_handler(:conversation_batch, conn, _params),
    do: render(conn, ConversationsAPI.batch(conn.query_string, conn.private.principal))

  defp apply_handler(:conversation_get, conn, %{"conversation_id" => id}),
    do: render(conn, ConversationsAPI.get(id, conn.query_string, conn.private.principal))

  defp apply_handler(:conversation_create, conn, _params),
    do:
      render(
        conn,
        Lifecycle.create(
          conn.private[:body],
          conn.query_string,
          Map.new(conn.req_headers),
          Auth.author(conn.private.principal)
        )
      )

  defp apply_handler(:conversation_update, conn, %{"conversation_id" => id}),
    do: render(conn, Lifecycle.update(id, conn.private[:body]))

  defp apply_handler(:conversation_delete, conn, %{"conversation_id" => id}),
    do: render(conn, Lifecycle.delete(id))

  defp apply_handler(:conversation_archive, conn, %{"conversation_id" => id}),
    do: render(conn, Lifecycle.archive(id))

  defp apply_handler(:conversation_final_response, conn, %{"conversation_id" => id}),
    do: render(conn, Lifecycle.final_response(id, conn.private.principal))

  defp apply_handler(:events_search, conn, %{"conversation_id" => id}),
    do: render(conn, Events.search(id, conn.query_string, conn.private.principal))

  defp apply_handler(:events_count, conn, %{"conversation_id" => id}),
    do: render(conn, Events.count(id, conn.query_string, conn.private.principal))

  defp apply_handler(:event_get, conn, %{"conversation_id" => id, "event_id" => event_id}),
    do: render(conn, Events.get(id, event_id, conn.private.principal))

  defp apply_handler(:events_batch, conn, %{"conversation_id" => id}),
    do: render(conn, Events.batch(id, conn.private[:body], conn.private.principal))

  defp apply_handler(:send_message, conn, %{"conversation_id" => id}),
    do:
      render(
        conn,
        ActorBox.Conversations.RunRoutes.send_message(
          id,
          conn.private[:body],
          Auth.author(conn.private.principal),
          conn.private.principal.on_behalf_of == nil
        )
      )

  # hooks_router.get_hooks: the project's and the user's hook files, merged.
  defp apply_handler(:hooks, conn, _params) do
    case ActorBox.Requests.body("HooksRequest", conn.private[:body]) do
      {:ok, request} ->
        config =
          ActorBox.Conversations.Hooks.load(
            ActorBox.Settings.Model.get(request, "project_dir"),
            ActorBox.Settings.Model.get(request, "load_project_hooks"),
            ActorBox.Settings.Model.get(request, "load_user_hooks")
          )

        {:ok, response} =
          ActorBox.Settings.Model.validate(
            "HooksResponse",
            PyJSON.object(hook_config: config && ActorBox.Settings.Model.dump(config, :plaintext))
          )

        json(conn, 200, ActorBox.Settings.Model.dump(response, :plaintext, by_alias: true))

      {:errors, errors} ->
        render(conn, ActorBox.Requests.unprocessable(errors))

      {:error, response} ->
        render(conn, response)
    end
  end

  defp apply_handler(:react, conn, %{"conversation_id" => id}),
    do: render(conn, ActorBox.Conversations.RunRoutes.react(id, conn.private[:body]))

  defp apply_handler(:ask_user_answer, conn, %{"conversation_id" => id}),
    do:
      render(
        conn,
        ActorBox.Conversations.RunRoutes.answer_ask(
          id,
          conn.private[:body],
          Auth.author(conn.private.principal)
        )
      )

  defp apply_handler(:respond_to_confirmation, conn, %{"conversation_id" => id}),
    do:
      render(
        conn,
        ActorBox.Conversations.RunRoutes.respond_to_confirmation(id, conn.private[:body])
      )

  defp apply_handler(:switch_llm, conn, %{"conversation_id" => id}),
    do: render(conn, ActorBox.Conversations.SwitchRoutes.switch_llm(id, conn.private[:body]))

  defp apply_handler(:switch_profile, conn, %{"conversation_id" => id}),
    do: render(conn, ActorBox.Conversations.SwitchRoutes.switch_profile(id, conn.private[:body]))

  defp apply_handler(:conversation_condense, conn, %{"conversation_id" => id}),
    do: render(conn, ActorBox.Conversations.SwitchRoutes.condense(id))

  defp apply_handler(:fork_conversation, conn, %{"conversation_id" => id}),
    do:
      render(
        conn,
        ActorBox.Conversations.Lifecycle.fork(id, conn.private[:body], conn.query_string)
      )

  defp apply_handler(:conversation_children, conn, %{"conversation_id" => id}),
    do: render(conn, ActorBox.Projects.Worker.children(id, conn.private[:body]))

  defp apply_handler(:conversation_mcp, conn, %{"conversation_id" => id}),
    do: render(conn, ActorBox.Conversations.SwitchRoutes.add_mcp_servers(id, conn.private[:body]))

  defp apply_handler(:conversation_secrets, conn, %{"conversation_id" => id}),
    do: render(conn, ActorBox.Conversations.SwitchRoutes.update_secrets(id, conn.private[:body]))

  defp apply_handler(:model_router_get, conn, %{"conversation_id" => id}),
    do: render(conn, ActorBox.Conversations.SwitchRoutes.model_router(id, conn.private.principal))

  defp apply_handler(:model_router_update, conn, %{"conversation_id" => id}),
    do: render(conn, ActorBox.Conversations.SwitchRoutes.update_router(id, conn.private[:body]))

  defp apply_handler(:model_router_route, conn, %{"conversation_id" => id}),
    do:
      render(conn, ActorBox.Conversations.SwitchRoutes.add_router_route(id, conn.private[:body]))

  defp apply_handler(:switch_reasoning_effort, conn, %{"conversation_id" => id}),
    do:
      render(
        conn,
        ActorBox.Conversations.SwitchRoutes.switch_reasoning_effort(id, conn.private[:body])
      )

  defp apply_handler(:goal_start, conn, %{"conversation_id" => id}),
    do: render(conn, ActorBox.Conversations.GoalRoutes.start(id, conn.private[:body]))

  defp apply_handler(:goal_stop, conn, %{"conversation_id" => id}),
    do: render(conn, ActorBox.Conversations.GoalRoutes.stop(id))

  defp apply_handler(:goal_resume, conn, %{"conversation_id" => id}),
    do: render(conn, ActorBox.Conversations.GoalRoutes.resume(id))

  defp apply_handler(:security_analyzer, conn, %{"conversation_id" => id}),
    do:
      render(
        conn,
        ActorBox.Conversations.RunRoutes.set_security_analyzer(id, conn.private[:body])
      )

  defp apply_handler(:confirmation_policy, conn, %{"conversation_id" => id}),
    do:
      render(
        conn,
        ActorBox.Conversations.RunRoutes.set_confirmation_policy(id, conn.private[:body])
      )

  defp apply_handler(:conversation_run, conn, %{"conversation_id" => id}),
    do: render(conn, ActorBox.Conversations.RunRoutes.run(id))

  defp apply_handler(:conversation_pause, conn, %{"conversation_id" => id}),
    do: render(conn, ActorBox.Conversations.RunRoutes.pause(id))

  defp apply_handler(:conversation_interrupt, conn, %{"conversation_id" => id}),
    do: render(conn, ActorBox.Conversations.RunRoutes.interrupt(id))

  defp apply_handler(:workspace_session_mint, conn, _params),
    do: ActorBox.WorkspaceCookie.mint(conn, conn.private.principal)

  defp apply_handler(:workspace_session_clear, conn, _params),
    do: ActorBox.WorkspaceCookie.clear(conn)

  defp apply_handler(:settings_get, conn, _params) do
    expose = conn |> get_req_header("x-expose-secrets") |> List.first()
    render(conn, SettingsAPI.get_settings(conn.private.principal, expose, client(conn)))
  end

  defp apply_handler(:settings_patch, conn, _params),
    do: render(conn, SettingsAPI.update_settings(conn.private[:body], client(conn)))

  defp apply_handler(:settings_agent_schema, conn, _params),
    do: render(conn, SettingsAPI.agent_schema())

  defp apply_handler(:settings_conversation_schema, conn, _params),
    do: render(conn, SettingsAPI.conversation_schema())

  defp apply_handler(:mcp_create, conn, %{"settings_key" => key}),
    do: render(conn, SettingsAPI.create_mcp_server(key, conn.private[:body], client(conn)))

  defp apply_handler(:mcp_patch, conn, %{"settings_key" => key}),
    do: render(conn, SettingsAPI.patch_mcp_server(key, conn.private[:body], client(conn)))

  defp apply_handler(:mcp_delete, conn, %{"settings_key" => key}),
    do: render(conn, SettingsAPI.delete_mcp_server(key, client(conn)))

  defp apply_handler(:mcp_test, conn, _params),
    do: render(conn, SettingsAPI.test_mcp_server(conn.private[:body]))

  defp apply_handler(handler, conn, params)
       when handler in [:git_changes, :git_diff, :git_commits, :git_commit_changes],
       do: render(conn, git(handler, params["sha"], conn))

  defp apply_handler(handler, conn, %{"runtime_conversation_id" => id} = params)
       when handler in [
              :runtime_git_changes,
              :runtime_git_diff,
              :runtime_git_commits,
              :runtime_git_commit_changes
            ] do
    route =
      handler |> Atom.to_string() |> String.replace_prefix("runtime_", "") |> String.to_atom()

    kind = route |> Atom.to_string() |> String.replace_prefix("git_", "") |> String.to_atom()
    query = conn.query_string

    render(
      conn,
      FilesAPI.runtime(
        id,
        query,
        fn -> ActorBox.Git.API.errors(kind, params["sha"], query) end,
        fn ->
          git(route, params["sha"], conn)
        end
      )
    )
  end

  defp apply_handler(:projects_list, conn, _params), do: render(conn, ProjectsAPI.list())

  defp apply_handler(:projects_summaries, conn, _params),
    do: render(conn, ProjectsAPI.summaries())

  defp apply_handler(:projects_create, conn, _params),
    do: render(conn, ProjectsAPI.create(conn.private[:body]))

  defp apply_handler(:project_get, conn, %{"project_id" => id}),
    do: render(conn, ProjectsAPI.get(id))

  defp apply_handler(:project_patch, conn, %{"project_id" => id}),
    do: render(conn, ProjectsAPI.patch(id, conn.private[:body]))

  defp apply_handler(:project_delete, conn, %{"project_id" => id}),
    do: render(conn, ProjectsAPI.delete(id, conn.query_string))

  defp apply_handler(:project_archive, conn, %{"project_id" => id}),
    do: render(conn, ProjectsAPI.archive(id))

  defp apply_handler(:project_conversations, conn, %{"project_id" => id}),
    do: render(conn, ProjectsAPI.conversations(id))

  defp apply_handler(:project_usage, conn, %{"project_id" => id}),
    do: render(conn, ProjectsAPI.usage(id))

  defp apply_handler(:project_remove_member, conn, %{"project_id" => p, "conversation_id" => c}),
    do: render(conn, ProjectsAPI.remove_member(p, c))

  defp apply_handler(:project_resolve, conn, %{"project_id" => p, "conversation_id" => c}),
    do: render(conn, ProjectsAPI.set_resolved(p, c, conn.private[:body], true))

  defp apply_handler(:project_reopen, conn, %{"project_id" => p, "conversation_id" => c}),
    do: render(conn, ProjectsAPI.set_resolved(p, c, nil, false))

  defp apply_handler(:project_transcript, conn, %{"project_id" => p, "conversation_id" => c}),
    do:
      render(
        conn,
        ProjectsMemoryAPI.transcript(p, c, conn.query_string, conn.private.principal)
      )

  defp apply_handler(:project_memory_list, conn, %{"project_id" => id}),
    do: render(conn, ProjectsMemoryAPI.list(id))

  defp apply_handler(:project_memory_get, conn, %{"project_id" => id, "name" => name}),
    do: render(conn, ProjectsMemoryAPI.read(id, name))

  defp apply_handler(:project_memory_put, conn, %{"project_id" => id, "name" => name}),
    do: render(conn, ProjectsMemoryAPI.write(id, name, conn.private[:body]))

  defp apply_handler(:project_memory_delete, conn, %{"project_id" => id, "name" => name}),
    do: render(conn, ProjectsMemoryAPI.delete(id, name, conn.query_string))

  defp apply_handler(:project_artifacts, conn, %{"project_id" => id}),
    do: render(conn, ProjectsArtifactsAPI.list(id))

  defp apply_handler(:project_artifact_upload, conn, %{"project_id" => id}),
    do:
      render(
        conn,
        ProjectsArtifactsAPI.upload(
          id,
          conn.private[:form] || [],
          conn.private.principal,
          conn.req_headers
        )
      )

  defp apply_handler(:project_artifact_from_conversation, conn, %{"project_id" => id}),
    do:
      render(
        conn,
        ProjectsArtifactsAPI.from_conversation(id, conn.private[:body], conn.private.principal)
      )

  defp apply_handler(:project_artifact_download, conn, %{"project_id" => id, "name" => name}),
    do: render(conn, ProjectsArtifactsAPI.download(id, name))

  defp apply_handler(:project_artifact_delete, conn, %{"project_id" => id, "name" => name}),
    do: render(conn, ProjectsArtifactsAPI.delete(id, name))

  defp apply_handler(:project_artifact_versions, conn, %{"project_id" => id, "name" => name}),
    do: render(conn, ProjectsArtifactsAPI.versions(id, name))

  defp apply_handler(:project_artifact_version, conn, %{
         "project_id" => id,
         "name" => name,
         "version" => version
       }),
       do: render(conn, ProjectsArtifactsAPI.download_version(id, name, version))

  defp apply_handler(:project_artifact_channel, conn, %{"project_id" => id, "name" => name}),
    do: render(conn, ProjectsArtifactsAPI.set_channel(id, name, conn.private[:body]))

  defp apply_handler(:project_artifact_comments, conn, %{"project_id" => id, "name" => name}),
    do: render(conn, ProjectsArtifactsAPI.comments(id, name))

  defp apply_handler(:project_artifact_comment, conn, %{"project_id" => id, "name" => name}),
    do:
      render(
        conn,
        ProjectsArtifactsAPI.add_comment(
          id,
          name,
          conn.private[:body],
          conn.private.principal,
          conn.req_headers
        )
      )

  defp apply_handler(handler, conn, %{"project_id" => id, "name" => name, "comment_id" => c})
       when handler in [:project_artifact_comment_resolve, :project_artifact_comment_reopen],
       do:
         render(
           conn,
           ProjectsArtifactsAPI.set_comment_resolved(
             id,
             name,
             c,
             handler == :project_artifact_comment_resolve,
             conn.private.principal,
             conn.req_headers
           )
         )

  defp apply_handler(:channels_list, conn, _params),
    do: render(conn, ActorBox.Projects.ChannelsAPI.list())

  defp apply_handler(:channel_create, conn, _params),
    do: render(conn, ActorBox.Projects.ChannelsAPI.create(conn.private[:body]))

  defp apply_handler(:channel_delete, conn, %{"name" => name}),
    do: render(conn, ActorBox.Projects.ChannelsAPI.delete(name))

  defp apply_handler(:channel_artifacts, conn, %{"name" => name}),
    do: render(conn, ActorBox.Projects.ChannelsAPI.artifacts(name))

  defp apply_handler(:inbox, conn, _params),
    do: render(conn, ActorBox.Inbox.get(conn.query_string))

  defp apply_handler(:inbox_resolve, conn, %{"conversation_id" => id}),
    do: render(conn, ActorBox.Inbox.set(id, true))

  defp apply_handler(:inbox_reopen, conn, %{"conversation_id" => id}),
    do: render(conn, ActorBox.Inbox.set(id, false))

  defp apply_handler(:vscode_url, conn, _params),
    do: render(conn, ActorBox.VSCode.API.url(ActorBox.Conversations.API.query(conn.query_string)))

  defp apply_handler(:vscode_status, conn, _params),
    do: render(conn, ActorBox.VSCode.API.status())

  defp apply_handler(handler, conn, %{"runtime_conversation_id" => id})
       when handler in [:runtime_vscode_url, :runtime_vscode_status] do
    kind = if handler == :runtime_vscode_url, do: :url, else: :status
    render(conn, ActorBox.VSCode.API.runtime(id, conn.query_string, kind))
  end

  defp apply_handler(:secrets_list, conn, _params),
    do:
      render(
        conn,
        SettingsAPI.list_secrets(conn.query_params["agent_profile_id"], client(conn))
      )

  defp apply_handler(:secret_put, conn, _params),
    do: render(conn, SettingsAPI.create_secret(conn.private[:body], client(conn)))

  defp apply_handler(:secret_get, conn, %{"name" => name}),
    do: render(conn, SettingsAPI.get_secret_value(name, client(conn)))

  defp apply_handler(:secret_delete, conn, %{"name" => name}),
    do: render(conn, SettingsAPI.delete_secret(name, client(conn)))

  defp apply_handler(:intelligent_ui_get, conn, _params),
    do: render(conn, ActorBox.IntelligentUI.get())

  defp apply_handler(:intelligent_ui_update, conn, _params),
    do: render(conn, ActorBox.IntelligentUI.update(conn.private[:body]))

  defp apply_handler(:intelligent_ui_test, conn, _params),
    do: render(conn, ActorBox.IntelligentUI.test())

  defp apply_handler(:suggested_replies, conn, %{"conversation_id" => id}),
    do: render(conn, ActorBox.IntelligentUI.suggested_replies(id, conn.private.principal))

  defp apply_handler(:experimental_list, conn, _params),
    do: render(conn, ActorBox.Settings.Experimental.list())

  defp apply_handler(:experimental_update, conn, %{"key" => key}),
    do: render(conn, ActorBox.Settings.Experimental.update(key, conn.private[:body]))

  defp apply_handler(:llm_providers, conn, _params),
    do: render(conn, ActorBox.LLM.Catalog.providers_response())

  defp apply_handler(:llm_models, conn, _params),
    do: render(conn, ActorBox.LLM.Catalog.models_response(conn.query_params["provider"]))

  defp apply_handler(:llm_verified, conn, _params),
    do: render(conn, ActorBox.LLM.Catalog.verified_response())

  defp apply_handler(:subscription_models, conn, _params),
    do: render(conn, Subscription.models())

  defp apply_handler(:subscription_status, conn, _params),
    do: render(conn, Subscription.status())

  defp apply_handler(:subscription_start, conn, _params),
    do: render(conn, Subscription.device_start())

  defp apply_handler(:subscription_poll, conn, _params) do
    case ActorBox.Requests.body("SubscriptionDevicePollRequest", conn.private[:body]) do
      {:ok, request} -> render(conn, Subscription.device_poll(request))
      {:errors, errors} -> render(conn, ActorBox.Requests.unprocessable(errors))
      {:error, response} -> render(conn, response)
    end
  end

  defp apply_handler(:subscription_logout, conn, _params),
    do: render(conn, Subscription.logout())

  defp apply_handler(:connections_list, conn, _params), do: render(conn, ConnectionsAPI.list())

  defp apply_handler(:connection_create, conn, _params),
    do: render(conn, ConnectionsAPI.create(conn.private[:body]))

  defp apply_handler(:connection_update, conn, %{"connection_id" => id}),
    do: render(conn, ConnectionsAPI.update(id, conn.private[:body]))

  defp apply_handler(:connection_delete, conn, %{"connection_id" => id}),
    do: render(conn, ConnectionsAPI.delete(id))

  defp apply_handler(:profiles_list, conn, _params), do: render(conn, ProfilesAPI.list())

  defp apply_handler(:profile_get, conn, %{"name" => name}) do
    expose = conn |> get_req_header("x-expose-secrets") |> List.first()
    render(conn, ProfilesAPI.get(name, conn.private.principal, expose))
  end

  defp apply_handler(:profile_save, conn, %{"name" => name}),
    do: render(conn, ProfilesAPI.save(name, conn.private[:body]))

  defp apply_handler(:profile_validate, conn, %{"name" => name}),
    do: render(conn, ProfilesAPI.validate(name, conn.private[:body]))

  defp apply_handler(:profile_delete, conn, %{"name" => name}),
    do: render(conn, ProfilesAPI.delete(name))

  defp apply_handler(:profile_rename, conn, %{"name" => name}),
    do: render(conn, ProfilesAPI.rename(name, conn.private[:body]))

  defp apply_handler(:profile_activate, conn, %{"name" => name}),
    do: render(conn, ProfilesAPI.activate(name))

  defp apply_handler(:agent_profiles_list, conn, _params),
    do: render(conn, AgentAPI.list(conn.private.principal))

  defp apply_handler(:agent_profile_get, conn, %{"name" => name}),
    do: render(conn, AgentAPI.get(name))

  defp apply_handler(:agent_profile_save, conn, %{"name" => name}),
    do: render(conn, AgentAPI.save(name, conn.private[:body]))

  defp apply_handler(:agent_profile_delete, conn, %{"name" => name}),
    do: render(conn, AgentAPI.delete(name))

  defp apply_handler(:agent_profile_rename, conn, %{"name" => name}),
    do: render(conn, AgentAPI.rename(name, conn.private[:body]))

  defp apply_handler(:agent_profile_activate, conn, %{"profile_id" => id}),
    do: render(conn, AgentAPI.activate(id))

  defp apply_handler(:agent_profile_materialize, conn, %{"name" => name}),
    do: render(conn, AgentAPI.materialize(name, conn.private[:body]))

  defp apply_handler(:meta_profiles_list, conn, _params), do: render(conn, MetaAPI.list())

  defp apply_handler(:meta_profile_get, conn, %{"name" => name}),
    do: render(conn, MetaAPI.get(name))

  defp apply_handler(:meta_profile_save, conn, %{"name" => name}),
    do: render(conn, MetaAPI.save(name, conn.private[:body]))

  defp apply_handler(:meta_profile_delete, conn, %{"name" => name}),
    do: render(conn, MetaAPI.delete(name))

  defp apply_handler(:meta_profile_activate, conn, %{"name" => name}),
    do: render(conn, MetaAPI.activate(name))

  defp apply_handler(:workspaces_list, conn, _params), do: render(conn, WorkspacesAPI.list())

  defp apply_handler(:workspaces_add, conn, _params),
    do: render(conn, WorkspacesAPI.add(conn.private[:body]))

  defp apply_handler(:workspace_delete, conn, _params),
    do: render(conn, WorkspacesAPI.delete(conn.query_string))

  defp apply_handler(:workspace_parents_add, conn, _params),
    do: render(conn, WorkspacesAPI.add_parents(conn.private[:body]))

  defp apply_handler(:workspace_parent_delete, conn, _params),
    do: render(conn, WorkspacesAPI.delete_parent(conn.query_string))

  defp apply_handler(:file_home, conn, _params),
    do: render(conn, FilesAPI.home(conn.query_string))

  defp apply_handler(:file_search_subdirs, conn, _params),
    do: render(conn, FilesAPI.search_subdirs(conn.query_string, conn.private.principal))

  defp apply_handler(:file_upload, conn, _params),
    do: render(conn, FilesAPI.upload(conn.query_string, conn.private[:form] || []))

  defp apply_handler(:file_download, conn, _params),
    do: render(conn, FilesAPI.download(conn.query_string))

  defp apply_handler(:file_create_directory, conn, _params),
    do: render(conn, FilesAPI.create_directory(conn.query_string))

  defp apply_handler(:file_trajectory, conn, %{"conversation_id" => id}),
    do: render(conn, FilesAPI.download_trajectory(id))

  defp apply_handler(:file_archive, conn, _params), do: render(conn, FilesAPI.archive())

  defp apply_handler(:runtime_file_upload, conn, %{"runtime_conversation_id" => id}) do
    form = conn.private[:form] || []
    query = conn.query_string

    render(
      conn,
      FilesAPI.runtime(id, query, fn -> FilesAPI.path_errors(query, form) end, fn ->
        FilesAPI.upload(query, form)
      end)
    )
  end

  defp apply_handler(:runtime_file_download, conn, %{"runtime_conversation_id" => id}) do
    query = conn.query_string

    render(
      conn,
      FilesAPI.runtime(id, query, fn -> FilesAPI.path_errors(query) end, fn ->
        FilesAPI.download(query)
      end)
    )
  end

  defp apply_handler(:runtime_file_create_directory, conn, %{"runtime_conversation_id" => id}) do
    query = conn.query_string

    render(
      conn,
      FilesAPI.runtime(id, query, fn -> FilesAPI.path_errors(query) end, fn ->
        FilesAPI.create_directory(query)
      end)
    )
  end

  defp apply_handler(:runtime_file_trajectory, conn, %{
         "runtime_conversation_id" => id,
         "conversation_id" => trajectory_id
       }) do
    render(
      conn,
      FilesAPI.runtime(
        id,
        conn.query_string,
        fn -> FilesAPI.trajectory_errors(trajectory_id) end,
        fn -> FilesAPI.download_trajectory(trajectory_id) end,
        trajectory_id
      )
    )
  end

  defp apply_handler(:skills_load, conn, _params),
    do: render(conn, SkillsAPI.load(conn.private[:body]))

  defp apply_handler(:skills_catalog, conn, _params), do: render(conn, SkillsAPI.catalog())
  defp apply_handler(:skills_sync, conn, _params), do: render(conn, SkillsAPI.sync())

  defp apply_handler(:skills_install, conn, _params),
    do: render(conn, SkillsAPI.install(conn.private[:body]))

  defp apply_handler(:skills_installed, conn, _params),
    do: render(conn, SkillsAPI.list_installed())

  defp apply_handler(:skills_get, conn, %{"skill_name" => name}),
    do: render(conn, SkillsAPI.get_installed(name))

  defp apply_handler(:skills_set_enabled, conn, %{"skill_name" => name}),
    do: render(conn, SkillsAPI.set_enabled(name, conn.private[:body]))

  defp apply_handler(:skills_uninstall, conn, %{"skill_name" => name}),
    do: render(conn, SkillsAPI.uninstall(name))

  defp apply_handler(:skills_refresh, conn, %{"skill_name" => name}),
    do: render(conn, SkillsAPI.refresh(name))

  defp apply_handler(:skills_marketplace, conn, _params),
    do: render(conn, SkillsAPI.marketplace())

  defp apply_handler(:plugins_load, conn, _params),
    do: render(conn, PluginsAPI.load(conn.private[:body]))

  defp apply_handler(:plugins_install, conn, _params),
    do: render(conn, PluginsAPI.install(conn.private[:body]))

  defp apply_handler(:plugins_installed, conn, _params),
    do: render(conn, PluginsAPI.list_installed())

  defp apply_handler(:plugins_get, conn, %{"plugin_name" => name}),
    do: render(conn, PluginsAPI.get_installed(name))

  defp apply_handler(:plugins_set_enabled, conn, %{"plugin_name" => name}),
    do: render(conn, PluginsAPI.set_enabled(name, conn.private[:body]))

  defp apply_handler(:plugins_uninstall, conn, %{"plugin_name" => name}),
    do: render(conn, PluginsAPI.uninstall(name))

  defp apply_handler(:plugins_refresh, conn, %{"plugin_name" => name}),
    do: render(conn, PluginsAPI.refresh(name))

  defp apply_handler(:plugins_marketplace, conn, _params),
    do: render(conn, PluginsAPI.marketplace())

  defp apply_handler(:bash_search, conn, params) do
    render(
      conn,
      BashAPI.with_service(
        params["runtime_conversation_id"],
        fn -> BashAPI.search_params(conn.query_string) end,
        &BashAPI.search/2
      )
    )
  end

  defp apply_handler(:bash_get, conn, %{"event_id" => event_id} = params),
    do:
      render(
        conn,
        BashAPI.with_service(
          params["runtime_conversation_id"],
          fn -> {[], event_id} end,
          &BashAPI.get/2
        )
      )

  defp apply_handler(:bash_batch, conn, params) do
    render(
      conn,
      BashAPI.with_service(
        params["runtime_conversation_id"],
        fn -> BashAPI.batch_params(conn.private[:body]) end,
        &BashAPI.batch/2
      )
    )
  end

  defp apply_handler(:bash_start, conn, params) do
    render(
      conn,
      BashAPI.with_service(
        params["runtime_conversation_id"],
        fn -> BashAPI.request_params(conn.private[:body]) end,
        &BashAPI.start/2
      )
    )
  end

  defp apply_handler(:bash_execute, conn, params) do
    render(
      conn,
      BashAPI.with_service(
        params["runtime_conversation_id"],
        fn -> BashAPI.request_params(conn.private[:body]) end,
        &BashAPI.execute/2
      )
    )
  end

  defp apply_handler(:bash_clear, conn, params),
    do:
      render(
        conn,
        BashAPI.with_service(params["runtime_conversation_id"], fn -> {[], nil} end, fn service,
                                                                                        _ ->
          BashAPI.clear(service)
        end)
      )

  defp apply_handler(:bash_stop, conn, %{"command_id" => id} = params) do
    render(
      conn,
      BashAPI.with_service(
        params["runtime_conversation_id"],
        fn -> BashAPI.stop_params(id) end,
        &BashAPI.stop/2
      )
    )
  end

  defp apply_handler(:openapi, conn, _params) do
    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(200, openapi(Config.root_path(Config.current())))
  end

  # The document is served as the Python server sends it. FastAPI adds the
  # root path as the server, after the components, when one is configured.
  defp openapi(root) do
    document = if Static.directory(), do: @openapi_static, else: @openapi

    if root == "",
      do: document,
      else:
        binary_part(document, 0, byte_size(document) - 1) <>
          ~s(,"servers":[{"url":) <> PyJSON.encode!(root) <> "}]}"
  end

  defp server_info do
    # Python sends int(seconds) through float fields: 12.0.
    uptime =
      div(
        System.monotonic_time(:millisecond) - :persistent_term.get({ActorBox, :started_at}),
        1000
      )

    # Python's keys, in Python's order; actor-box's own facts stand where
    # Python reports its interpreter.
    PyJSON.object(
      uptime: uptime * 1.0,
      idle_time: ActorBox.IdleClock.idle_seconds() * 1.0,
      title: "OpenHands Agent Server",
      version: @version,
      sdk_version: @version,
      tools_version: @version,
      workspace_version: @version,
      build_git_sha: System.get_env("OPENHANDS_BUILD_GIT_SHA", "unknown"),
      build_git_ref: System.get_env("OPENHANDS_BUILD_GIT_REF", "unknown"),
      implementation: "actor-box",
      elixir_version: System.version(),
      otp_release: System.otp_release(),
      usable_tools: [],
      runtime_idle_timeout_seconds: nil,
      conversation_runtime: "local",
      available_conversation_runtimes: [],
      # Only what is really implemented is advertised: clients use these to
      # decide which routes to call.
      capabilities: [
        "conversation_configuration_additions_v1",
        "conversation_model_router_routes_v1",
        "conversation_mcp_install_v1",
        "conversation_reactions_v1",
        # Projects can be archived, and a project created without a
        # working_dir gets a folder the server makes and removes with it.
        "projects_archive_v1"
      ],
      app_backend_ingress_url: nil,
      max_foreground_terminal_timeout_seconds: nil,
      docs: "/docs",
      redoc: "/redoc"
    )
  end

  # WebSockets. A credential on the upgrade request is checked here, before
  # the upgrade, so a bad one refuses the handshake (403) as in Python.
  defp upgrade(conn, route, params) do
    conn = fetch_query_params(conn)
    config = Config.current()

    legacy_key =
      conn.query_params["session_api_key"] ||
        conn |> get_req_header("x-session-api-key") |> List.first()

    bearer = Auth.bearer_token(conn)

    options =
      case ActorBox.Sockets.ConversationSocket.query(route, conn.query_string) do
        {:ok, options} -> options
        :error -> :error
      end

    principal =
      cond do
        not Auth.enabled?(config) -> {:ok, %Auth.Principal{}}
        legacy_key == nil and bearer == nil -> :first_frame
        true -> Auth.authenticate(config, [legacy_key], bearer, allow_read: true)
      end

    cond do
      # A dormant server refuses every socket before the handshake (Python
      # closes with 1013 before accept, which the server sends as a 403).
      not Init.open?() ->
        conn |> send_resp(403, "") |> halt()

      Map.has_key?(params, "conversation_id") and not Wire.uuid?(params["conversation_id"]) ->
        conn |> send_resp(403, "") |> halt()

      # Invalid query parameters: FastAPI closes with 1008 before accept.
      options == :error ->
        conn |> send_resp(403, "") |> halt()

      principal == :error ->
        conn |> send_resp(403, "") |> halt()

      true ->
        principal = if principal == :first_frame, do: nil, else: elem(principal, 1)

        conn
        |> WebSockAdapter.upgrade(Socket, Socket.new(route, params, principal, options),
          timeout: :infinity
        )
        |> halt()
    end
  end

  defp websocket_upgrade?(conn) do
    conn |> get_req_header("upgrade") |> Enum.any?(&(String.downcase(&1) == "websocket"))
  end

  # What a ported handler answers (see ActorBox.Settings.API).
  defp render(conn, {:error, response}), do: render(conn, response)
  # Response(status_code=...): no body, no content type.
  defp render(conn, {:empty, status}), do: Plug.Conn.send_resp(conn, status, "")
  defp render(conn, {:json, status, body}), do: json(conn, status, body)

  defp render(conn, {:raw_json, status, bytes}) do
    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(status, bytes)
  end

  defp render(conn, {:text, status, text}) do
    conn
    |> put_resp_header("content-type", "text/plain; charset=utf-8")
    |> send_resp(status, text)
  end

  defp render(conn, {:server_error, status, detail}), do: server_error(conn, status, detail)

  # A file download: Starlette's FileResponse, as an attachment.
  defp render(conn, {:file, path, filename}) do
    case File.stat(path, time: :posix) do
      {:ok, stat} ->
        Static.file_response(conn, path, stat,
          content_type: "application/octet-stream",
          filename: filename,
          conditional: false
        )

      {:error, reason} ->
        render(conn, {:unhandled, "File at path #{path} could not be read: #{reason}"})
    end
  end

  # A FileResponse with headers of its own.
  defp render(conn, {:file, path, filename, headers}) do
    conn
    |> Plug.Conn.merge_resp_headers(headers)
    |> render({:file, path, filename})
  end

  # A file built for this response and removed once it is sent.
  defp render(conn, {:temp_file, path, filename}) do
    render(conn, {:file, path, filename})
  after
    File.rm(path)
  end

  # An exception the Python server does not catch: its handler's 500, with
  # a fresh error id.
  defp render(conn, {:unhandled, message}) do
    json(
      conn,
      500,
      PyJSON.object(
        detail: "Internal Server Error",
        exception: message,
        error_id: Wire.uuid_hex()
      )
    )
  end

  # request.client.host
  defp client(conn), do: conn.remote_ip |> :inet.ntoa() |> to_string()

  defp git(:git_changes, _sha, conn),
    do: ActorBox.Git.API.changes(conn.query_string, conn.private.principal)

  defp git(:git_diff, _sha, conn),
    do: ActorBox.Git.API.diff(conn.query_string, conn.private.principal)

  defp git(:git_commits, _sha, conn),
    do: ActorBox.Git.API.commits(conn.query_string, conn.private.principal)

  defp git(:git_commit_changes, sha, conn),
    do: ActorBox.Git.API.commit_changes(sha, conn.query_string, conn.private.principal)

  defp json(conn, status, body) do
    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(status, PyJSON.encode!(body))
  end

  # A 5xx the Python server raises on purpose: its handler hides the detail
  # and shows the exception text, `"<status>: <detail>"`.
  defp server_error(conn, status, detail) do
    json(
      conn,
      status,
      PyJSON.object(detail: "Internal Server Error", exception: "#{status}: #{detail}")
    )
  end
end
