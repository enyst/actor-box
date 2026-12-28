defmodule ActorBox.Conversations.EventLogTest do
  # The event shapes are the SDK's (`ActionEvent` with a `FinishAction`,
  # `MessageEvent`); the rules are `get_agent_final_response` and
  # `EventLog.path_to_root` in the SDK.
  use ExUnit.Case, async: true

  alias ActorBox.Conversations.EventLog
  alias ActorBox.PyJSON

  defp message(id, source, text, parent \\ nil) do
    PyJSON.object(
      [id: id, source: source] ++
        if(parent, do: [parent_id: parent], else: []) ++
        [
          llm_message:
            PyJSON.object(role: "assistant", content: [PyJSON.object(type: "text", text: text)]),
          kind: "MessageEvent"
        ]
    )
  end

  defp finish(id, text, parent) do
    PyJSON.object(
      id: id,
      source: "agent",
      parent_id: parent,
      tool_name: "finish",
      action: PyJSON.object(message: text, kind: "FinishAction"),
      kind: "ActionEvent"
    )
  end

  defp update(id),
    do:
      PyJSON.object(
        id: id,
        source: "environment",
        key: "tags",
        kind: "ConversationStateUpdateEvent"
      )

  defp answer(events, leaf \\ nil) do
    leaf = EventLog.active_leaf(events, leaf, false)
    events |> EventLog.active_branch(leaf) |> EventLog.final_response()
  end

  test "the agent's last finish message, else its last reply, on the active branch" do
    assert answer([]) == ""
    assert answer([message("u", "user", "hi")]) == ""

    # Legacy events without parent_id chain linearly; trailing state updates
    # are not the leaf.
    assert answer([message("u", "user", "hi"), message("a", "agent", "hello"), update("s")]) ==
             "hello"

    events = [
      message("u", "user", "hi"),
      message("a", "agent", "draft", "u"),
      finish("f", "done", "a")
    ]

    assert answer(events) == "done"

    # Another branch from the user's message: HEAD decides.
    events = events ++ [message("b", "agent", "other branch", "u")]
    assert answer(events) == "other branch"
    assert answer(events, "f") == "done"
    assert answer(events, "missing") == ""
  end

  test "an empty finish takes this turn's reply, never a previous turn's" do
    events = [
      message("a0", "agent", "old"),
      message("u", "user", "again", "a0"),
      finish("f", "", "u")
    ]

    assert answer(events) == ""

    events = [
      message("u", "user", "go"),
      message("a", "agent", "this turn", "u"),
      finish("f", "", "a")
    ]

    assert answer(events) == "this turn"
  end

  test "appends stamp the parent and keep the length marker" do
    # unique_integer restarts with each run: a random name, so no earlier
    # run's events are found there.
    dir =
      Path.join(
        System.tmp_dir!(),
        "actor-box-events-#{Base.encode16(:crypto.strong_rand_bytes(8))}"
      )

    File.mkdir_p!(dir)

    first = EventLog.append(dir, EventLog.state_update("tags", PyJSON.object(k: "v")), nil, false)
    refute PyJSON.Object.has_key?(first, "parent_id")

    second = EventLog.append(dir, EventLog.pause_event(), nil, false)
    assert PyJSON.Object.get(second, "parent_id") == "__root__"

    third = EventLog.append(dir, EventLog.state_update("max_budget_per_run", nil), nil, false)
    assert PyJSON.Object.get(third, "parent_id") == PyJSON.Object.get(second, "id")
    refute PyJSON.Object.has_key?(third, "value")

    names = dir |> Path.join("events") |> File.ls!() |> Enum.sort()
    assert ".eventlog-len-3.marker" in names
    refute ".eventlog-len-2.marker" in names
    assert Enum.count(names, &String.starts_with?(&1, "event-0000")) == 3
    assert length(EventLog.read(dir)) == 3
  end
end
