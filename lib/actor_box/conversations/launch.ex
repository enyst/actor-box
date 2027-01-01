defmodule ActorBox.Conversations.Launch do
  @moduledoc """
  The agent a new conversation starts with, built as the Python server
  builds it (`launch.launch_source`, then the SDK's `launch.finalize`):

  - from `agent_settings`: validated as agent settings, the tool set
    resolved for this runtime (the browser only when a Chromium is found
    and `enable_browser` is on), then `OpenHandsAgentSettings.create_agent`
    (built-in tools folded into `include_default_tools`, the condenser and
    critic built from their settings);
  - from `agent`: the agent as the request gave it;
  - from `agent_profile_id`: the profile resolved against the profile,
    LLM-profile, MCP and meta-profile stores
    (`ActorBox.Conversations.ProfileLaunch`), then built as from settings.

  The request's `client_tools` are registered
  (`ActorBox.Conversations.ClientTools`). `worktree` asks for a Git
  worktree: a workspace outside a repository, or in one with no commit,
  gets none, as in Python.

  Then the launch-time fields: `current_datetime` set to now (in the
  timezone of the value it replaces), `load_memory` from the server's
  settings, the system-message suffix of `agent_launch_additions`, its
  skills, and the tools of the experimental features that are on.

  What needs parts of the runtime not ported yet answers 501: an Agent
  Profile (`agent_profile_id`, resolved against the profile, LLM-profile,
  MCP and skill stores), an ACP agent (its command resolution probes the
  installed binaries), a subscription LLM (a stored ChatGPT login), client
  tools and worktrees.
  """

  alias ActorBox.{Config, PyJSON}
  alias ActorBox.Conversations.{ClientTools, ProfileLaunch}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model

  @external_resource "priv/python/launch.json"
  {:ok, data} = PyJSON.decode(File.read!("priv/python/launch.json"))
  @tool_modules Object.get(data, "tool_modules").pairs |> Map.new()
  @context_windows Object.get(data, "context_windows").pairs |> Map.new()

  @default_exec_tools ~w(terminal file_editor task_tracker)
  @browser "browser_tool_set"

  @doc """
  The launched agent (`%Model{}` of `Agent`) for a validated
  `StartConversationRequest` and the `LaunchedAgentProfile` it records (nil
  without a profile), or `{:error, response}`. `settings` is the server's
  `PersistedSettings` (or nil).
  """
  def launch(request, cipher, settings, project_role \\ nil) do
    additions = Model.get(request, "agent_launch_additions")

    with {:ok, agent, launched} <- source(request, cipher, settings),
         {:ok, client_tools} <-
           ClientTools.register(Model.get(request, "client_tools"), Map.keys(@tool_modules)),
         :ok <- worktree(request) do
      {:ok, finalize(agent, additions, settings, client_tools, project_role), launched}
    end
  end

  defp not_ported(what),
    do: {:error, {:json, 501, %{detail: "Not implemented in actor-box yet: #{what}"}}}

  defp source(request, cipher, settings) do
    case Model.get(request, "agent_profile_id") do
      nil ->
        with {:ok, agent} <- source(request, cipher), do: {:ok, agent, nil}

      id ->
        additions = Model.get(request, "agent_launch_additions")

        with {:ok, resolved} <- ProfileLaunch.resolve(id, additions, settings, cipher),
             {:ok, agent} <- create_agent(resolved.settings, resolved.raw) do
          {:ok, agent, resolved.launched}
        end
    end
  end

  # _plan_conversation_worktree: a workspace that is not in a Git
  # repository, or one with no commit to branch from, gets none and the
  # launch goes on. Creating a worktree is not ported.
  defp worktree(request) do
    if Model.get(request, "worktree") do
      dir = request |> Model.get("workspace") |> Model.get("working_dir")
      plan_worktree(dir, Model.get(request, "worktree_options"))
    else
      :ok
    end
  end

  @doc """
  `_plan_conversation_worktree` for the workspace at `dir` with
  `worktree_options` (or nil): `:ok` when none would be made, else the
  501 of an unported worktree.
  """
  def plan_worktree(dir, options) do
    dir = dir |> to_string() |> Path.expand()

    cond do
      not File.dir?(dir) ->
        :ok

      not git_ok?(dir, ~w(rev-parse --show-toplevel)) ->
        :ok

      options && Model.get(options, "base") == "ref" ->
        not_ported("conversation worktrees")

      git_ok?(dir, ["rev-parse", "--verify", "--quiet", start_point(dir, options) <> "^{commit}"]) ->
        not_ported("conversation worktrees")

      true ->
        :ok
    end
  end

  # _worktree_start_point: HEAD for base "head"; else the remote's default
  # branch (origin/HEAD's target, after `git fetch origin`: a failed fetch
  # keeps the cached refs), then a local main, then master, then HEAD.
  defp start_point(dir, options) do
    root = git_output(dir, ~w(rev-parse --show-toplevel))

    if options && Model.get(options, "base") == "head" do
      "HEAD"
    else
      # One fetch per plan: the ref is resolved once.
      case origin_head(root) do
        "refs/remotes/origin/" <> branch ->
          "origin/" <> branch

        _ ->
          cond do
            git_ok?(root, ~w(show-ref --verify --quiet refs/heads/main)) -> "main"
            git_ok?(root, ~w(show-ref --verify --quiet refs/heads/master)) -> "master"
            true -> "HEAD"
          end
      end
    end
  end

  defp origin_head(root) do
    if git_ok?(root, ~w(remote get-url origin)) do
      fetch_origin(root)
      git_output(root, ~w(symbolic-ref refs/remotes/origin/HEAD))
    else
      ""
    end
  end

  # _fetch_origin: 60 seconds at most, never prompting; a failure is
  # Python's warning, and the cached refs stay. At the deadline the git
  # process itself is killed, not only left behind.
  @fetch_timeout 60_000
  defp fetch_origin(root) do
    case run_bounded(root, ~w(fetch origin), @fetch_timeout) do
      {:ok, 0} ->
        :ok

      other ->
        require Logger

        Logger.warning(
          "git fetch origin failed while choosing worktree start point for #{root}; " <>
            "using cached refs. Error: #{inspect(other)}"
        )
    end
  end

  defp run_bounded(dir, args, timeout) do
    git = System.find_executable("git")

    port =
      Port.open({:spawn_executable, git}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: args,
        cd: dir,
        env: [{~c"GIT_TERMINAL_PROMPT", ~c"0"}]
      ])

    {:os_pid, pid} = Port.info(port, :os_pid)
    deadline = System.monotonic_time(:millisecond) + timeout
    await_exit(port, pid, deadline)
  rescue
    error -> {:error, error}
  end

  defp await_exit(port, pid, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, _}} -> await_exit(port, pid, deadline)
      {^port, {:exit_status, status}} -> {:ok, status}
    after
      left ->
        System.cmd("kill", ["-KILL", Integer.to_string(pid)], stderr_to_stdout: true)
        catch_close(port)
        {:error, :timeout}
    end
  end

  defp catch_close(port) do
    Port.close(port)
  rescue
    _ -> :ok
  end

  defp git_ok?(dir, args) do
    {_, status} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    status == 0
  rescue
    _ -> false
  end

  defp git_output(dir, args) do
    case System.cmd("git", args, cd: dir, stderr_to_stdout: true) do
      {out, 0} -> String.trim(out)
      _ -> ""
    end
  rescue
    _ -> ""
  end

  # launch_source: the request's agent, or one built from its settings.
  defp source(request, cipher) do
    case Model.get(request, "agent") do
      %Model{name: "Agent"} = agent ->
        if Model.get(request, "secrets_encrypted"),
          do: decrypted(agent, cipher),
          else: {:ok, agent}

      %Model{} ->
        not_ported("ACP agents")

      nil ->
        from_settings(Model.get(request, "agent_settings"), request, cipher)
    end
  end

  defp decrypted(agent, nil) do
    _ = agent

    {:error,
     {:unhandled,
      "Cannot decrypt secrets: cipher not configured. Set OH_SECRET_KEY environment variable."}}
  end

  defp decrypted(agent, cipher) do
    case Model.validate(agent.name, Model.dump(agent, :plaintext), %{cipher: cipher}) do
      {:ok, agent} -> {:ok, agent}
      {:error, reason} -> {:error, {:unhandled, inspect(reason)}}
    end
  end

  defp from_settings(raw, request, cipher) do
    context = if Model.get(request, "secrets_encrypted"), do: %{cipher: cipher}, else: %{}

    if Model.get(request, "secrets_encrypted") and cipher == nil do
      decrypted(nil, nil)
    else
      case Model.validate_agent_settings(raw, context) do
        {:ok, %Model{name: "ACPAgentSettings"}} ->
          not_ported("ACP agents")

        {:ok, settings} ->
          create_agent(settings, raw)

        {:error, {:validation, errors}} ->
          launch_error(
            "Invalid agent_settings: " <>
              ActorBox.PyErrors.validation_error(
                "tagged-union[OpenHandsAgentSettings,LLMAgentSettings,ACPAgentSettings]",
                errors
              )
          )

        {:error, other} ->
          launch_error("Invalid agent_settings: #{inspect(other)}")
      end
    end
  end

  defp launch_error(message), do: {:error, {:json, 422, %{detail: message}}}

  ## OpenHandsAgentSettings.create_agent

  defp create_agent(settings, raw) do
    llm = Model.get(settings, "llm")

    if Model.get(llm, "auth_type") == "subscription" do
      not_ported("subscription LLMs")
    else
      specs =
        settings
        |> Model.get("tools")
        |> launch_tool_specs(browser_available?())
        |> ActorBox.Settings.Validators.merge_duplicate_tools()

      {tools, include_default} =
        Enum.reduce(specs, {[], ["FinishTool"]}, fn spec, {tools, defaults} ->
          name = Model.get(spec, "name")
          params = Model.get(spec, "params")

          case builtin_class(name) do
            nil ->
              {tools ++ [spec], defaults}

            class ->
              cond do
                params != %Object{} ->
                  {tools ++ [tool(class, params)], List.delete(defaults, class)}

                class in defaults ->
                  {tools, defaults}

                true ->
                  {tools, defaults ++ [class]}
              end
          end
        end)

      {tools, include_default} = classify_tool(settings, tools, include_default)

      with {:ok, condenser} <- build_condenser(Model.get(settings, "condenser"), llm, raw),
           {:ok, critic} <- build_critic(Model.get(settings, "verification"), llm) do
        input =
          PyJSON.object(
            llm: llm,
            tools: tools,
            mcp_config: Model.get(settings, "mcp_config"),
            include_default_tools: include_default,
            agent_context: Model.get(settings, "agent_context"),
            persona: Model.get(settings, "persona"),
            condenser: condenser,
            critic: critic,
            tool_concurrency_limit: Model.get(settings, "tool_concurrency_limit")
          )

        case Model.validate("Agent", input) do
          {:ok, agent} -> {:ok, agent}
          {:error, reason} -> launch_error(inspect(reason))
        end
      else
        {:error, {:json, _, _}} = error -> error
        {:error, reason} -> launch_error(inspect(reason))
      end
    end
  end

  defp tool(name, params),
    do: Model.nested!("Tool", PyJSON.object(name: name, params: params), %{})

  # The built-in tool class a name (class name or tool name) resolves to.
  defp builtin_class(name) do
    builtins = Model.constants()["builtin_tools"].pairs

    case List.keyfind(builtins, name, 0) || Enum.find(builtins, fn {_, tool} -> tool == name end) do
      {class, _tool} -> class
      nil -> nil
    end
  end

  defp classify_tool(settings, tools, defaults) do
    if Model.get(settings, "enable_classify_and_switch_llm_tool") do
      params =
        [
          active_meta_profile: Model.get(settings, "active_meta_profile"),
          meta_profile:
            case Model.get(settings, "meta_profile") do
              nil -> nil
              profile -> Model.dump(profile, :plaintext)
            end,
          meta_profile_llms: Model.get(settings, "meta_profile_llms")
        ]
        |> Enum.filter(fn {_, v} -> ActorBox.Settings.Validators.truthy?(v) end)
        |> PyJSON.object()

      class = "ClassifyAndSwitchLLMTool"

      {Enum.reject(tools, &(Model.get(&1, "name") == class)) ++ [tool(class, params)],
       List.delete(defaults, class)}
    else
      {tools, defaults}
    end
  end

  # launch_tool_specs: None is the standard set (the browser only where it
  # can run) plus switch_llm; a list is kept, without the browser when it
  # cannot run.
  defp launch_tool_specs(nil, browser?) do
    names = @default_exec_tools ++ if(browser?, do: [@browser], else: []) ++ ["switch_llm"]
    Enum.map(names, &tool(&1, %Object{}))
  end

  defp launch_tool_specs(tools, true), do: tools

  defp launch_tool_specs(tools, false),
    do: Enum.reject(tools, &(Model.get(&1, "name") == @browser))

  @doc """
  `live_launch_runtime(...).browser_available`: `enable_browser` (default
  on) and a Chromium found where `BrowserToolExecutor.check_chromium_available`
  looks on Linux.
  """
  def browser_available?(config \\ Config.current()) do
    config.extra["enable_browser"] != false and chromium() != nil
  end

  # The `:chromium` application setting overrides the search (tests): a
  # path, or false for none.
  defp chromium do
    case Application.fetch_env(:actor_box, :chromium) do
      {:ok, value} -> value || nil
      :error -> find_chromium()
    end
  end

  defp find_chromium do
    standard =
      ~w(/usr/bin/google-chrome /usr/bin/google-chrome-stable /usr/bin/chromium
         /usr/bin/chromium-browser /usr/bin/microsoft-edge /usr/bin/microsoft-edge-stable)

    caches =
      case System.get_env("PLAYWRIGHT_BROWSERS_PATH") do
        path when path not in [nil, "", "0"] -> [Path.expand(path)]
        _ -> []
      end ++ [Path.join(System.user_home() || "/", ".cache/ms-playwright")]

    playwright =
      for cache <- caches,
          dir <- Path.wildcard(Path.join(cache, "chromium-*")),
          exe <- [Path.join(dir, "chrome-linux64/chrome"), Path.join(dir, "chrome-linux/chrome")],
          do: exe

    Enum.find(standard ++ playwright, &File.exists?/1) ||
      Enum.find_value(
        ~w(google-chrome chrome chromium chromium-browser microsoft-edge),
        &System.find_executable/1
      )
  end

  ## Condenser and critic

  defp build_condenser(settings, llm, raw) do
    condenser_llm = Model.put(llm, "usage_id", "condenser")

    case {settings.name, Model.get(settings, "enabled")} do
      {_, false} ->
        {:ok, nil}

      {"NoOpCondenserSettings", _} ->
        Model.validate("NoOpCondenser", %Object{})

      {"AgentResetCondenserSettings", _} ->
        hard =
          if Model.get(settings, "emergency_summary"),
            do: PyJSON.object(llm: condenser_llm)

        Model.validate(
          "AgentResetCondenser",
          PyJSON.object(
            warning_thresholds: Model.get(settings, "warning_thresholds"),
            hard_condenser: hard
          )
        )

      {"LLMSummarizingCondenserSettings", _} ->
        kwargs =
          settings
          |> Model.dump(:plaintext)
          |> Map.get(:pairs)
          |> Enum.reject(fn {k, v} -> k in ["enabled", "condenser_kind"] or v == nil end)

        given =
          case raw do
            %Object{} -> Object.get(raw, "condenser")
            _ -> nil
          end

        kwargs =
          if match?(%Object{}, given) and Object.has_key?(given, "max_tokens"),
            do: kwargs,
            else:
              (case effective_max_input_tokens(llm) do
                 nil -> kwargs
                 tokens -> List.keystore(kwargs, "max_tokens", 0, {"max_tokens", tokens})
               end)

        Model.validate("LLMSummarizingCondenser", %Object{
          pairs: [{"llm", condenser_llm} | kwargs]
        })
    end
  end

  @doc """
  `LLM.effective_max_input_tokens` without network: `max_input_tokens`,
  else the context window LiteLLM's metadata gives the model's canonical
  name (recorded in `priv/python/launch.json`).
  """
  def effective_max_input_tokens(llm) do
    case Model.get(llm, "max_input_tokens") do
      tokens when is_integer(tokens) and tokens > 0 ->
        tokens

      _ ->
        name = Model.get(llm, "model_canonical_name") || Model.get(llm, "model")
        Map.get(@context_windows, name)
    end
  end

  defp build_critic(verification, llm) do
    api_key = Model.get(verification, "critic_api_key") || Model.get(llm, "api_key")

    cond do
      not Model.get(verification, "critic_enabled") ->
        {:ok, nil}

      api_key == nil ->
        {:ok, nil}

      true ->
        refinement =
          if Model.get(verification, "enable_iterative_refinement"),
            do:
              PyJSON.object(
                success_threshold: Model.get(verification, "critic_threshold"),
                max_iterations: Model.get(verification, "max_refinement_iterations")
              )

        overrides =
          [
            server_url: Model.get(verification, "critic_server_url"),
            model_name: Model.get(verification, "critic_model_name")
          ]
          |> Enum.reject(fn {_, v} -> v == nil end)

        Model.validate(
          "APIBasedCritic",
          PyJSON.object(
            [
              api_key: api_key,
              mode: Model.get(verification, "critic_mode"),
              iterative_refinement: refinement
            ] ++ overrides
          )
        )
    end
  end

  ## finalize

  @doc """
  `finalize` of an agent a child copies from its parent: only its
  launch-time `current_datetime` changes.
  """
  def launch_time(agent), do: with_current_datetime(agent)

  defp finalize(agent, additions, settings, client_tools, project_role) do
    agent = with_current_datetime(agent)
    agent = if load_memory?(settings), do: update_context(agent, "load_memory", true), else: agent

    agent =
      case additions && Model.get(additions, "system_message_suffix_append") do
        suffix when is_binary(suffix) ->
          if String.trim(suffix) == "", do: agent, else: append_suffix(agent, String.trim(suffix))

        _ ->
          agent
      end

    agent = if project_role, do: with_project_role(agent, project_role), else: agent

    agent =
      case additions && Model.get(additions, "skills") do
        [_ | _] = skills -> with_launch_skills(agent, skills)
        _ -> agent
      end

    agent |> with_tools(client_tools) |> with_tools(experimental_tools(settings))
  end

  # _with_project_role: the role's prompt (unless the agent has an inline
  # system_prompt), its project context and its tools. `role` is
  # `%{prompt_filename, context, tools}`, the tools as `{name, params}`.
  defp with_project_role(agent, role) do
    agent =
      if Model.get(agent, "system_prompt") == nil,
        do: Model.put(agent, "system_prompt_filename", role.prompt_filename),
        else: agent

    agent =
      case role.context do
        text when is_binary(text) ->
          if String.trim(text) == "",
            do: agent,
            else: update_context(agent, "project_context", String.trim(text))

        _ ->
          agent
      end

    with_tools(agent, Enum.map(role.tools, fn {name, params} -> tool(name, params) end))
  end

  defp context(agent) do
    case Model.get(agent, "agent_context") do
      nil -> Model.nested!("AgentContext", PyJSON.object(current_datetime: nil), %{})
      context -> context
    end
  end

  defp update_context(agent, field, value),
    do: Model.put(agent, "agent_context", Model.put(context(agent), field, value))

  defp with_current_datetime(agent) do
    case Model.get(agent, "agent_context") do
      %Model{} = context ->
        case now_like(Model.get(context, "current_datetime")) do
          nil -> agent
          now -> Model.put(agent, "agent_context", Model.put(context, "current_datetime", now))
        end

      _ ->
        agent
    end
  end

  # _now_in_timezone_of: now, in the value's timezone (local time for a
  # naive value); nil for text that is not a datetime.
  defp now_like(nil), do: nil

  defp now_like(value) when is_binary(value) do
    case ActorBox.PyDatetime.parse(value) do
      {:ok, text} ->
        case Regex.run(~r/(Z|[+-]\d{2}:\d{2})\z/, text) do
          nil -> Model.now_iso()
          ["Z", _] -> utc_now_iso()
          [_, offset] -> now_in_offset(offset)
        end

      _ ->
        nil
    end
  end

  defp now_like(_), do: nil

  defp utc_now_iso, do: now_in_offset("+00:00")

  defp now_in_offset(offset) do
    [sign, hh, mm] = Regex.run(~r/\A([+-])(\d{2}):(\d{2})\z/, offset, capture: :all_but_first)

    seconds =
      (String.to_integer(hh) * 3600 + String.to_integer(mm) * 60) *
        if(sign == "-", do: -1, else: 1)

    dt = DateTime.add(DateTime.utc_now(), seconds, :second)
    {micro, _} = dt.microsecond

    base =
      :io_lib.format("~4..0B-~2..0B-~2..0BT~2..0B:~2..0B:~2..0B", [
        dt.year,
        dt.month,
        dt.day,
        dt.hour,
        dt.minute,
        dt.second
      ])
      |> IO.iodata_to_binary()

    frac =
      if micro == 0, do: "", else: "." <> String.pad_leading(Integer.to_string(micro), 6, "0")

    base <> frac <> if(seconds == 0, do: "Z", else: offset)
  end

  defp append_suffix(agent, addition) do
    existing = (Model.get(context(agent), "system_message_suffix") || "") |> String.trim()
    suffix = if existing == "", do: addition, else: existing <> "\n\n" <> addition
    update_context(agent, "system_message_suffix", suffix)
  end

  defp with_launch_skills(agent, skills) do
    context = context(agent)
    own = Model.get(context, "skills")

    taken =
      MapSet.new(Enum.map(own, &Model.get(&1, "name")) ++ Model.get(context, "disabled_skills"))

    {added, _} =
      Enum.reduce(skills, {[], taken}, fn skill, {added, taken} ->
        name = Model.get(skill, "name")

        if MapSet.member?(taken, name),
          do: {added, taken},
          else: {added ++ [skill], MapSet.put(taken, name)}
      end)

    if added == [], do: agent, else: update_context(agent, "skills", own ++ added)
  end

  defp with_tools(agent, []), do: agent

  defp with_tools(agent, tools) do
    existing = MapSet.new(Model.get(agent, "tools"), &Model.get(&1, "name"))
    added = Enum.reject(tools, &MapSet.member?(existing, Model.get(&1, "name")))
    if added == [], do: agent, else: Model.put(agent, "tools", Model.get(agent, "tools") ++ added)
  end

  # The settings' agent_context.load_memory (ACP settings may have none).
  defp load_memory?(nil), do: false

  defp load_memory?(settings) do
    agent_settings = Model.get(settings, "agent_settings")

    case agent_settings && Model.get(agent_settings, "agent_context") do
      %Model{} = context -> Model.get(context, "load_memory") == true
      _ -> false
    end
  end

  # experimental_feature_tools.
  defp experimental_tools(nil), do: []

  defp experimental_tools(settings) do
    switches = Model.get(settings, "experimental_features")

    [{"ask_user", "ask_user"}, {"message_edits", "edit_message"}]
    |> Enum.filter(fn {key, _} -> Object.get(switches, key) == true end)
    |> Enum.map(fn {_, name} -> tool(name, %Object{}) end)
  end

  @doc """
  The tool modules a new conversation's `meta.json` records: the request's,
  plus, for each of the agent's tools the server registers, its module.
  """
  def tool_module_qualnames(requested, agent) do
    Enum.reduce(Model.get(agent, "tools"), requested, fn tool, acc ->
      name = Model.get(tool, "name")

      case Map.fetch(@tool_modules, name) do
        {:ok, module} -> Object.put_new(acc, name, module)
        :error -> acc
      end
    end)
  end
end
