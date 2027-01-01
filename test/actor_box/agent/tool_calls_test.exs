defmodule ActorBox.Agent.ToolCallsTest do
  # normalize_tool_call's aliases, terminal fallback and file_editor
  # inference, as the SDK answers them (values taken from
  # openhands.sdk.agent.utils on the same calls), seen through the
  # ActionEvent's stored call; and the streamed tool-call deltas merged.
  use ExUnit.Case, async: true

  alias ActorBox.Agent.{ToolCalls, Tools}
  alias ActorBox.LLM.ChatCompletions
  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  setup_all do
    agent =
      PyJSON.object(
        tools: Enum.map(~w(terminal file_editor task_tracker), &PyJSON.object(name: &1)),
        include_default_tools: ["FinishTool"]
      )

    {:ok, tools} = Tools.resolve(agent, "/w")
    %{tools: tools}
  end

  @cases [
    {"git", ~s({"command":"status"}), "terminal", ~s({"command": "git status"})},
    {"git", ~s({"command":"git log"}), "terminal", ~s({"command": "git log"})},
    {"git", "{}", "terminal", ~s({"command": "git"})},
    {"reset", ~s({"command":"--hard","summary":"s"}), "terminal",
     ~s({"summary": "s", "command": "reset --hard"})},
    {"bash", ~s({"command":"ls"}), "terminal", ~s({"command": "ls"})},
    {"ls", "{}", "terminal", ~s({"command": "ls"})},
    {"pwd", "{}", "terminal", ~s({"command": "pwd"})},
    {"file_editor</function>", ~s({"path":"/x"}), "file_editor",
     ~s({"command": "view", "path": "/x"})},
    {"str_replace", ~s({"old_str":"a","new_str":"b","path":"/x"}), "file_editor",
     ~s({"command": "str_replace", "old_str": "a", "new_str": "b", "path": "/x"})},
    {"file_editor", ~s({"insert_line":3,"path":"/x"}), "file_editor",
     ~s({"command": "insert", "insert_line": 3, "path": "/x"})},
    {"finish", ~s({"message":"m","securtiy_risk":"LOW","x":null}), "finish",
     ~s({"message": "m", "security_risk": "LOW"})}
  ]

  for {name, arguments, tool, stored} <- @cases do
    @case {name, arguments, tool, stored}
    test "#{name} #{arguments}", %{tools: tools} do
      {name, arguments, tool, stored} = @case
      [event | _] = events(tools, name, arguments)
      call = Object.get(event, "tool_call")
      assert Object.get(call, "name") == tool
      assert Object.get(call, "arguments") == stored
    end
  end

  test "an unknown shell-like name with arguments is not found", %{tools: tools} do
    [_, error] = events(tools, "ls", ~s({"a":1}))

    assert Object.get(error, "error") ==
             "Tool 'ls' not found. Available: ['terminal', 'file_editor', 'task_tracker', 'finish']"
  end

  test "file_editor arguments with no hint", %{tools: tools} do
    [_, error] = events(tools, "file_editor", ~s({"x":1}))

    assert Object.get(error, "error") ==
             "Error validating tool 'file_editor': Cannot infer 'command' for tool 'file_editor' from empty arguments {'x': 1}. Expected one of: str_replace, insert, create, view with appropriate arguments (e.g., old_str for str_replace, path for view).. Parameters provided: ['x']"
  end

  test "grep with a pattern becomes a terminal search", %{tools: tools} do
    [event | _] = events(tools, "grep", ~s({"pattern":"foo bar","path":"src","include":"*.py"}))
    command = event |> Object.get("action") |> Object.get("command")

    if System.find_executable("rg"),
      do: assert(command == "rg -n -i 'foo bar' src --sortr=modified -g '*.py'"),
      else: assert(command == "grep -R -I -n -i 'foo bar' src '--include=*.py'")
  end

  test "streamed tool-call deltas are merged by index" do
    chunk = fn delta ->
      PyJSON.encode!(PyJSON.object(id: "r1", choices: [PyJSON.object(index: 0, delta: delta)]))
    end

    piece = fn index, fields -> PyJSON.object([index: index] ++ fields) end

    events = [
      chunk.(
        PyJSON.object(
          tool_calls: [
            piece.(0, id: "a", function: PyJSON.object(name: "finish", arguments: "{\"mes"))
          ]
        )
      ),
      chunk.(
        PyJSON.object(
          tool_calls: [piece.(1, id: "b", function: PyJSON.object(name: "think", arguments: ""))]
        )
      ),
      chunk.(
        PyJSON.object(
          tool_calls: [piece.(0, function: PyJSON.object(arguments: "sage\": \"x\"}"))]
        )
      )
    ]

    {:ok, response} = ChatCompletions.parse_stream(nil, events)
    [a, b] = response.tool_calls
    assert Object.get(a, "id") == "a"
    assert a |> Object.get("function") |> Object.get("arguments") == ~s({"message": "x"})
    assert b |> Object.get("function") |> Object.get("name") == "think"
    assert response.content == nil
  end

  defp events(tools, name, arguments) do
    call =
      PyJSON.object(
        id: "call_1",
        type: "function",
        function: PyJSON.object(name: name, arguments: arguments)
      )

    response = %{
      tool_calls: [call],
      content: nil,
      reasoning_content: nil,
      thinking_blocks: [],
      id: "r"
    }

    {:ok, events} = ToolCalls.events(response, %{attempt_id: "abc"}, tools)
    events
  end

  # ParallelToolExecutor: an executor that raises gives an internal
  # AgentErrorEvent, so the run goes on instead of stopping with it.
  test "an executor that raises gives an internal tool error" do
    action_event =
      PyJSON.object(
        id: "a1",
        tool_name: "task_tracker",
        tool_call_id: "call-1",
        action: PyJSON.object(command: "view", task_list: [], kind: "TaskTrackerAction")
      )

    event =
      ExUnit.CaptureLog.with_log(fn -> ToolCalls.execute(action_event, %{conv_dir: 123}) end)
      |> elem(0)

    assert Object.get(event, "kind") == "AgentErrorEvent"
    assert Object.get(event, "source") == "agent"
    assert Object.get(event, "tool_call_id") == "call-1"
    assert Object.get(event, "error") =~ ~r/\AError executing tool 'task_tracker': /
    assert Object.get(Object.get(event, "classification"), "kind") == "internal"
  end
end
