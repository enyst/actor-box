defmodule ActorBox.Conversations.Hooks do
  @moduledoc """
  The SDK's hooks (`openhands/sdk/hooks`) for command hooks: which hooks
  an event runs (`HookConfig.get_hooks_for_event`, `HookMatcher.matches`),
  running them (`HookExecutor.execute`: a shell command in the workspace,
  the event's JSON on stdin, in a session of its own so a timeout stops
  what it started), reading their answer (exit 2 blocks; stdout's JSON
  `decision`, `reason`, `additionalContext`, `continue`), and the
  `HookExecutionEvent` each one leaves (`HookEventProcessor`). Async
  hooks start and are not waited for; they are stopped at their timeout.

  `load/3` is the agent server's `hooks_service.load_hooks`: the
  project's `.openhands/hooks.json` and the user's merged.

  Prompt and agent hooks (an LLM's verdict) are not ported:
  `unported/1` names them so a launch can refuse them.

  A config here is the `HookConfig` as a plain dump (`Object`, field
  names).
  """

  alias ActorBox.{PyJSON, Wire}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model

  require Logger

  @events ~w(pre_tool_use post_tool_use user_prompt_submit session_start session_end stop)
  @types %{
    "pre_tool_use" => "PreToolUse",
    "post_tool_use" => "PostToolUse",
    "user_prompt_submit" => "UserPromptSubmit",
    "session_start" => "SessionStart",
    "session_end" => "SessionEnd",
    "stop" => "Stop"
  }
  @max_log 50_000
  @truncated "\n<TRUNCATED>"

  ## Loading

  @doc """
  `load_hooks`: the project's and the user's hook files, merged (the
  project's first, a file read once when both name it); nil when none
  has hooks. A file that does not validate is skipped with a warning.
  """
  def load(project_dir, load_project?, load_user?) do
    paths =
      if load_project? and project_dir not in [nil, ""],
        do: [Path.join([project_dir, ".openhands", "hooks.json"])],
        else: []

    paths =
      if load_user? do
        user = Path.join(ActorBox.Skills.Paths.persistence_dir(), "hooks.json")
        if Enum.any?(paths, &same_file?(user, &1)), do: paths, else: paths ++ [user]
      else
        paths
      end

    paths |> Enum.map(&load_file/1) |> Enum.reject(&is_nil/1) |> merge()
  end

  defp same_file?(a, b), do: ActorBox.Files.Policy.resolve(a) == ActorBox.Files.Policy.resolve(b)

  defp load_file(path) do
    with true <- File.exists?(path),
         {:ok, text} <- File.read(path),
         {:ok, data} <- PyJSON.decode(text),
         {:ok, config} <- Model.validate("HookConfig", data) do
      if empty?(config), do: nil, else: config
    else
      false ->
        nil

      error ->
        Logger.warning("Failed to load hooks from #{path}: #{inspect(error)}")
        nil
    end
  end

  @doc "`HookConfig.merge`: each event's matchers concatenated; nil when empty."
  def merge([]), do: nil

  def merge(configs) do
    input =
      PyJSON.object(
        for event <- @events do
          {event, Enum.flat_map(configs, &(Model.dump(Model.get(&1, event), :plaintext) || []))}
        end
      )

    {:ok, merged} = Model.validate("HookConfig", input)
    if empty?(merged), do: nil, else: merged
  end

  defp empty?(%Model{} = config), do: Enum.all?(@events, &(Model.get(config, &1) == []))

  @doc "The hook types of `config` (a dump) not ported: prompt and agent hooks."
  def unported(nil), do: []

  def unported(%Object{} = config) do
    for event <- @events,
        matcher <- Object.get(config, event) || [],
        hook <- Object.get(matcher, "hooks") || [],
        type = Object.get(hook, "type"),
        type in ["prompt", "agent"],
        uniq: true,
        do: type
  end

  ## Which hooks run

  @doc "`has_hooks_for_event`: whether the event has any matcher."
  def any?(nil, _event), do: false
  def any?(config, event), do: (Object.get(config, event) || []) != []

  @doc "`get_hooks_for_event`: the hooks of every matcher that matches."
  def for_event(nil, _event, _tool), do: []

  def for_event(config, event, tool) do
    for matcher <- Object.get(config, event) || [],
        matches?(Object.get(matcher, "matcher") || "*", tool),
        hook <- Object.get(matcher, "hooks") || [],
        do: hook
  end

  @metacharacters String.graphemes("|.*+?[]()^$\\")

  # HookMatcher.matches: wildcard, /regex/, a pattern with regex
  # metacharacters (an invalid one falls back to exact), else exact.
  defp matches?(matcher, _tool) when matcher in ["*", ""], do: true
  defp matches?(_matcher, nil), do: false

  defp matches?(matcher, tool) do
    explicit =
      String.starts_with?(matcher, "/") and String.ends_with?(matcher, "/") and
        String.length(matcher) > 2

    cond do
      explicit ->
        fullmatch(String.slice(matcher, 1..-2//1), tool) == true

      Enum.any?(@metacharacters, &String.contains?(matcher, &1)) ->
        case fullmatch(matcher, tool) do
          :invalid -> matcher == tool
          matched -> matched
        end

      true ->
        matcher == tool
    end
  end

  defp fullmatch(pattern, text) do
    case Regex.compile("\\A(?:" <> pattern <> ")\\z", "u") do
      {:ok, regex} -> Regex.match?(regex, text)
      _ -> :invalid
    end
  end

  ## Running

  @doc """
  `HookExecutor.execute_all`: each hook run in order, stopping after the
  first that blocks when `stop_on_block`. `payload` is the `HookEvent`'s
  fields (event_type, tool_name, tool_input, tool_response, message,
  metadata); `context` has `:working_dir` and `:session_id`. A list of
  `{hook, result}`.
  """
  def run_all(hooks, payload, context, stop_on_block) do
    Enum.reduce_while(hooks, [], fn hook, acc ->
      result = execute(hook, payload, context)
      acc = acc ++ [{hook, result}]
      if stop_on_block and result.blocked, do: {:halt, acc}, else: {:cont, acc}
    end)
  end

  defp result(fields), do: Map.merge(default(), Map.new(fields))

  defp default do
    %{
      success: true,
      blocked: false,
      exit_code: 0,
      stdout: "",
      stderr: "",
      decision: nil,
      reason: nil,
      additional_context: nil,
      error: nil,
      async_started: false
    }
  end

  @doc "`HookResult.should_continue`."
  def continue?(result), do: not result.blocked and result.decision != "deny"

  @doc "`HookManager.get_blocking_reason`."
  def blocking_reason(results) do
    Enum.find_value(results, fn {_hook, result} ->
      if result.blocked do
        cond do
          result.reason not in [nil, ""] -> result.reason
          result.stderr != "" -> py_strip(result.stderr)
          true -> "Blocked by hook"
        end
      end
    end)
  end

  defp execute(hook, payload, context) do
    command = Object.get(hook, "command") || ""

    cond do
      Object.get(hook, "type") in ["prompt", "agent"] ->
        # Refused at launch; a stored config from elsewhere falls open.
        result(
          success: false,
          decision: "allow",
          reason: "Not implemented in actor-box yet: #{Object.get(hook, "type")} hooks",
          error: "Not implemented in actor-box yet: #{Object.get(hook, "type")} hooks"
        )

      command == "" ->
        result(
          success: false,
          exit_code: -1,
          error: "'command' is required when type is 'command'"
        )

      true ->
        env = environment(hook, payload, context)
        input = event_json(payload, context)
        timeout = Object.get(hook, "timeout") || 60

        if Object.get(hook, "async_") || Object.get(hook, "async"),
          do: start_async(command, input, env, context.working_dir, timeout),
          else: run_command(command, input, env, context.working_dir, timeout)
    end
  end

  # HookEvent.model_dump_json().
  defp event_json(payload, context) do
    PyJSON.object(
      event_type: payload.event_type,
      tool_name: Map.get(payload, :tool_name),
      tool_input: Map.get(payload, :tool_input),
      tool_response: Map.get(payload, :tool_response),
      message: Map.get(payload, :message),
      session_id: context.session_id,
      working_dir: context.working_dir,
      metadata: Map.get(payload, :metadata, PyJSON.object([]))
    )
    |> PyJSON.encode_pydantic!()
  end

  # sanitized_env() and the hook's own variables; the rest unset.
  defp environment(hook, payload, context) do
    keep =
      ActorBox.Tools.Terminal.Env.sanitized()
      |> Map.put("OPENHANDS_PROJECT_DIR", context.working_dir)
      |> Map.put("OPENHANDS_SESSION_ID", context.session_id || "")
      |> Map.put("OPENHANDS_EVENT_TYPE", payload.event_type)

    keep =
      if Map.get(payload, :tool_name),
        do: Map.put(keep, "OPENHANDS_TOOL_NAME", payload.tool_name),
        else: keep

    keep =
      if root = Object.get(hook, "plugin_root"),
        do: Map.put(keep, "PLUGIN_ROOT", root),
        else: keep

    dropped =
      for {name, _} <- System.get_env(), not Map.has_key?(keep, name), do: {~c"#{name}", false}

    dropped ++ for({name, value} <- keep, do: {~c"#{name}", ~c"#{value}"})
  end

  # The command in a session of its own (its group id written first), its
  # stdin from a file and its stderr to one.
  @script ~S(echo $$ > "$0"; exec /bin/sh -c "$1" < "$2" 2> "$3")

  defp spawn_command(command, input, env, working_dir, stderr \\ nil) do
    dir = Path.join(System.tmp_dir!(), "actor-box-hook-" <> Wire.uuid_hex())
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    stdin = Path.join(dir, "stdin")
    pid_file = Path.join(dir, "pid")
    File.write!(stdin, input)
    err = stderr || Path.join(dir, "stderr")
    # setsid's own complaints (a killed child) go nowhere.
    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        args: [
          "-c",
          ~S(exec setsid -w /bin/sh -c "$0" "$@" 2>/dev/null),
          @script,
          pid_file,
          command,
          stdin,
          err
        ],
        cd: working_dir,
        env: env
      ])

    {port, dir, pid_file, err}
  end

  defp run_command(command, input, env, working_dir, timeout) do
    {port, dir, pid_file, err} = spawn_command(command, input, env, working_dir)

    try do
      case collect(port, System.monotonic_time(:millisecond) + timeout * 1000, []) do
        {:ok, stdout, status} ->
          stderr = err |> File.read() |> elem_or("") |> text()
          parsed(status, text(stdout), stderr)

        :timeout ->
          stop_group(pid_file)
          result(success: false, exit_code: -1, error: "Hook timed out after #{timeout} seconds")
      end
    after
      File.rm_rf(dir)
    end
  rescue
    error ->
      result(
        success: false,
        exit_code: -1,
        error: "Hook execution failed: #{Exception.message(error)}"
      )
  end

  defp elem_or({:ok, value}, _), do: value
  defp elem_or(_, default), do: default

  defp collect(port, deadline, acc) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} -> collect(port, deadline, [acc, data])
      {^port, {:exit_status, status}} -> {:ok, IO.iodata_to_binary(acc), status}
    after
      left ->
        try do
          Port.close(port)
        rescue
          _ -> :ok
        end

        :timeout
    end
  end

  # _terminate_process: the group signalled, then killed after a second.
  defp stop_group(pid_file) do
    case pid_file |> File.read() |> elem_or("") |> String.trim() |> Integer.parse() do
      {pgid, ""} ->
        System.cmd("kill", ["-s", "TERM", "--", "-#{pgid}"], stderr_to_stdout: true)
        Process.sleep(1000)
        System.cmd("kill", ["-s", "KILL", "--", "-#{pgid}"], stderr_to_stdout: true)

      _ ->
        :ok
    end
  end

  defp start_async(command, input, env, working_dir, timeout) do
    Task.Supervisor.start_child(ActorBox.Conversations.RunSupervisor, fn ->
      {port, dir, pid_file, _} = spawn_command(command, input, env, working_dir, "/dev/null")

      case collect(port, System.monotonic_time(:millisecond) + timeout * 1000, []) do
        :timeout -> stop_group(pid_file)
        _ -> :ok
      end

      File.rm_rf(dir)
    end)

    result(async_started: true)
  rescue
    error ->
      result(
        success: false,
        exit_code: -1,
        error: "Failed to start async hook: #{Exception.message(error)}"
      )
  end

  # text=True: universal newlines.
  defp text(bytes),
    do:
      bytes
      |> String.replace_invalid()
      |> String.replace("\r\n", "\n")
      |> String.replace("\r", "\n")

  # The exit code, then stdout's JSON object when it has one.
  defp parsed(status, stdout, stderr) do
    base =
      result(
        success: status == 0,
        blocked: status == 2,
        exit_code: status,
        stdout: stdout,
        stderr: stderr
      )

    with true <- py_strip(stdout) != "",
         {:ok, %Object{} = data} <- PyJSON.decode(py_strip(stdout)) do
      base
      |> decide(Object.get(data, "decision"))
      |> then(fn r ->
        if Object.has_key?(data, "reason"),
          do: %{r | reason: optional_str(Object.get(data, "reason"))},
          else: r
      end)
      |> then(fn r ->
        if Object.has_key?(data, "additionalContext"),
          do: %{r | additional_context: py_str(Object.get(data, "additionalContext"))},
          else: r
      end)
      |> then(fn r ->
        if Object.has_key?(data, "continue") and not truthy?(Object.get(data, "continue")),
          do: %{r | blocked: true},
          else: r
      end)
    else
      _ -> base
    end
  end

  defp decide(r, value) when is_binary(value) do
    case String.downcase(value) do
      "allow" -> %{r | decision: "allow"}
      "deny" -> %{r | decision: "deny", blocked: true}
      _ -> r
    end
  end

  defp decide(r, _), do: r

  defp optional_str(nil), do: nil
  defp optional_str(value), do: py_str(value)

  defp py_str(value) when is_binary(value), do: value
  defp py_str(true), do: "True"
  defp py_str(false), do: "False"
  defp py_str(nil), do: "None"
  defp py_str(value), do: ActorBox.Settings.Validators.py_repr(value)

  defp truthy?(value),
    do: value not in [false, nil, 0, +0.0, "", []] and value != %Object{pairs: []}

  defp py_strip(text), do: ActorBox.Skills.Frontmatter.py_strip(text)

  ## Events

  @doc """
  The `HookExecutionEvent` of one hook's run (`_emit_hook_execution_event`):
  `opts` may give `tool_name`, `action_id`, `message_id`, `hook_input`.
  Unset fields are left out, as a saved event leaves them.
  """
  def execution_event(event, hook, result, opts \\ []) do
    fields = [
      id: Wire.uuid4(),
      timestamp: ActorBox.Conversations.EventLog.timestamp(),
      source: "hook",
      hook_event_type: Map.fetch!(@types, event),
      hook_command: display_command(hook),
      tool_name: opts[:tool_name],
      success: result.success,
      blocked: result.blocked,
      exit_code: result.exit_code,
      stdout: truncate(result.stdout) || "",
      stderr: truncate(result.stderr) || "",
      reason: truncate(result.reason),
      additional_context: truncate(result.additional_context),
      error: truncate(result.error),
      action_id: opts[:action_id],
      message_id: opts[:message_id],
      hook_input: opts[:hook_input],
      kind: "HookExecutionEvent"
    ]

    PyJSON.object(Enum.reject(fields, fn {_, v} -> v == nil end))
  end

  @doc "The `HookEventType` value of a config field."
  def type(event), do: Map.fetch!(@types, event)

  # HookDefinition.display_command.
  defp display_command(hook) do
    command = Object.get(hook, "command") || ""
    type = Object.get(hook, "type") || "command"
    name = Object.get(hook, "name")

    cond do
      command != "" ->
        command

      name != nil ->
        "#{type}-hook:#{name}"

      type == "prompt" and Object.get(hook, "prompt") not in [nil, ""] ->
        "#{type}-hook:#{String.slice(Object.get(hook, "prompt"), 0, 20)}"

      type == "agent" and Object.get(hook, "system_prompt") not in [nil, ""] ->
        "#{type}-hook:#{String.slice(Object.get(hook, "system_prompt"), 0, 20)}"

      true ->
        "#{type}-hook:#{type}"
    end
  end

  # _truncate_hook_log.
  defp truncate(nil), do: nil

  # Lengths in code points, as Python's len.
  defp truncate(value) do
    points = String.to_charlist(value)

    if length(points) <= @max_log,
      do: value,
      else: List.to_string(Enum.take(points, @max_log - String.length(@truncated))) <> @truncated
  end
end
