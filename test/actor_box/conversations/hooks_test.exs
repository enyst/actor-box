defmodule ActorBox.Conversations.HooksTest do
  use ExUnit.Case, async: true

  alias ActorBox.Conversations.Hooks
  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  @moduletag :tmp_dir

  defp config(event, matcher, hooks) do
    PyJSON.object([{event, [PyJSON.object(matcher: matcher, hooks: hooks)]}])
  end

  defp hook(fields), do: PyJSON.object(Keyword.merge([type: "command", timeout: 5], fields))

  defp run(
         command,
         dir,
         payload \\ %{event_type: "PreToolUse", tool_name: "terminal"},
         opts \\ []
       ) do
    [{_, result}] =
      Hooks.run_all(
        [hook([command: command] ++ opts)],
        payload,
        %{working_dir: dir, session_id: "s-1"},
        true
      )

    result
  end

  # HookMatcher.matches, as Python answered each case.
  test "matchers match as the SDK's do" do
    cases = [
      {"*", "x", true},
      {"", "x", true},
      {"terminal", "terminal", true},
      {"terminal", "terminal2", false},
      {"/file_.*/", "file_editor", true},
      {"/file_.*/", "xfile_editor", false},
      {"file.*", "file_editor", true},
      {"a|b", "b", true},
      {"a|b", "ab", false},
      {"[", "[", true},
      {"/[/", "[", false},
      {"//", "//", true},
      {"terminal", nil, false},
      {"*", nil, true},
      {"é.", "éa", true}
    ]

    for {matcher, tool, expected} <- cases do
      found = Hooks.for_event(config("stop", matcher, [hook(command: "true")]), "stop", tool)
      assert found != [] == expected, "#{inspect(matcher)} on #{inspect(tool)}"
    end
  end

  test "exit codes and the JSON answer", %{tmp_dir: dir} do
    assert %{success: true, blocked: false, exit_code: 0} = run("true", dir)

    assert %{success: false, blocked: true, exit_code: 2, stderr: "no\n"} =
             run("echo no >&2; exit 2", dir)

    assert %{success: false, blocked: false, exit_code: 1} = run("exit 1", dir)

    denied = run(~S(echo '{"decision": "DENY", "reason": 3}'), dir)
    assert %{blocked: true, decision: "deny", reason: "3"} = denied
    refute Hooks.continue?(denied)

    assert %{blocked: true, decision: nil} = run(~S(echo '{"continue": 0}'), dir)

    assert %{blocked: false, additional_context: "x"} =
             run(~S(echo '{"additionalContext": "x"}'), dir)

    # Any exit code: stdout's JSON is read.
    assert %{success: false, exit_code: 1, additional_context: "y"} =
             run(~S(echo '{"additionalContext": "y"}'; exit 1), dir)

    # Not an object: the exit code alone decides.
    assert %{blocked: false, reason: nil} = run("echo '[1]'", dir)

    assert Hooks.blocking_reason([{nil, run("echo '  why  ' >&2; exit 2", dir)}]) == "why"
    assert Hooks.blocking_reason([{nil, run("exit 2", dir)}]) == "Blocked by hook"
  end

  test "the hook reads the event on stdin, with its variables, in the workspace", %{tmp_dir: dir} do
    payload = %{
      event_type: "PreToolUse",
      tool_name: "terminal",
      tool_input: PyJSON.object(command: "ls")
    }

    result =
      run(
        ~S(cat; echo; pwd; echo "$OPENHANDS_PROJECT_DIR|$OPENHANDS_SESSION_ID|$OPENHANDS_EVENT_TYPE|$OPENHANDS_TOOL_NAME|$PLUGIN_ROOT"),
        dir,
        payload,
        plugin_root: "/plug"
      )

    [stdin, cwd, vars] = String.split(result.stdout, "\n", trim: true)
    {:ok, event} = PyJSON.decode(stdin)

    assert event.pairs == [
             {"event_type", "PreToolUse"},
             {"tool_name", "terminal"},
             {"tool_input", PyJSON.object(command: "ls")},
             {"tool_response", nil},
             {"message", nil},
             {"session_id", "s-1"},
             {"working_dir", dir},
             {"metadata", %Object{}}
           ]

    assert cwd == dir
    assert vars == "#{dir}|s-1|PreToolUse|terminal|/plug"
  end

  test "a hook past its timeout is stopped with what it started", %{tmp_dir: dir} do
    marker = Path.join(dir, "late")

    started = System.monotonic_time(:millisecond)
    result = run("(sleep 3; touch #{marker}) & sleep 30", dir, %{event_type: "Stop"}, timeout: 1)

    assert %{success: false, exit_code: -1, error: "Hook timed out after 1 seconds"} = result
    assert System.monotonic_time(:millisecond) - started < 5_000
    Process.sleep(3_000)
    refute File.exists?(marker)
  end

  test "an async hook starts and is not waited for", %{tmp_dir: dir} do
    marker = Path.join(dir, "async")
    result = run("sleep 1; cat > #{marker}", dir, %{event_type: "SessionStart"}, async_: true)
    assert %{success: true, async_started: true} = result
    refute File.exists?(marker)
    Process.sleep(2_000)
    assert File.read!(marker) =~ ~s("event_type":"SessionStart")
  end

  test "stop_on_block stops after the first hook that blocks", %{tmp_dir: dir} do
    hooks = [hook(command: "exit 2"), hook(command: "touch ran")]
    context = %{working_dir: dir, session_id: nil}
    assert [{_, %{blocked: true}}] = Hooks.run_all(hooks, %{event_type: "Stop"}, context, true)
    refute File.exists?(Path.join(dir, "ran"))
    assert [_, _] = Hooks.run_all(hooks, %{event_type: "Stop"}, context, false)
    assert File.exists?(Path.join(dir, "ran"))
  end

  test "the execution event leaves unset fields out and truncates logs" do
    long = String.duplicate("é", 50_010)

    event =
      Hooks.execution_event(
        "pre_tool_use",
        hook(command: "", name: "n"),
        %{
          success: true,
          blocked: false,
          exit_code: 0,
          stdout: long,
          stderr: "",
          reason: nil,
          additional_context: nil,
          error: nil
        },
        tool_name: "terminal"
      )

    assert Object.get(event, "hook_command") == "command-hook:n"
    assert Object.get(event, "hook_event_type") == "PreToolUse"
    stdout = Object.get(event, "stdout")
    assert String.length(stdout) == 50_000
    assert String.ends_with?(stdout, "\n<TRUNCATED>")
    refute Object.has_key?(event, "reason")
    refute Object.has_key?(event, "action_id")
  end
end
