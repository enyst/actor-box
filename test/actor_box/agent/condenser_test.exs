defmodule ActorBox.Agent.CondenserTest do
  use ExUnit.Case, async: true

  alias ActorBox.Agent.Condenser
  alias ActorBox.PyJSON

  defp msg(id, role, source),
    do:
      PyJSON.object(
        id: id,
        source: source,
        llm_message: PyJSON.object(role: role, content: [PyJSON.object(type: "text", text: id)]),
        kind: "MessageEvent"
      )

  defp act(id, call, response, thinking \\ false),
    do:
      PyJSON.object(
        id: id,
        source: "agent",
        thought: [],
        thinking_blocks:
          if(thinking, do: [PyJSON.object(type: "thinking", thinking: "hm")], else: []),
        action: PyJSON.object(kind: "FinishAction"),
        tool_name: "finish",
        tool_call_id: call,
        tool_call: PyJSON.object(id: call, name: "finish", arguments: "{}"),
        llm_response_id: response,
        kind: "ActionEvent"
      )

  defp obs(id, call, action),
    do:
      PyJSON.object(
        id: id,
        source: "environment",
        action_id: action,
        tool_name: "finish",
        tool_call_id: call,
        kind: "ObservationEvent"
      )

  # The same view in the SDK (View.from_events(...).manipulation_indices,
  # openhands-agent-server@99d282b) gives [0, 1, 2, 6, 7, 11, 12]: not
  # inside the batch a1/a2, not between a call and its result, not inside
  # the tool loop a3 (thinking blocks) to o4.
  defp events do
    [
      PyJSON.object(id: "sp", source: "agent", kind: "SystemPromptEvent"),
      msg("m1", "user", "user"),
      act("a1", "t1", "r1"),
      act("a2", "t2", "r1"),
      obs("o1", "t1", "a1"),
      obs("o2", "t2", "a2"),
      msg("m2", "assistant", "agent"),
      act("a3", "t3", "r2", true),
      obs("o3", "t3", "a3"),
      act("a4", "t4", "r3"),
      obs("o4", "t4", "a4"),
      msg("m3", "user", "user")
    ]
  end

  test "where a view of tool calls can be cut" do
    assert Condenser.manipulation_indices(events()) == [0, 1, 2, 6, 7, 11, 12]
  end

  test "an action still waiting for its result" do
    events = events() ++ [act("a5", "t5", "r4")]
    assert Condenser.unmatched_action_ids(events) == MapSet.new(["a5"])
    assert Condenser.manipulation_indices(events) == [0, 1, 2, 6, 7, 11, 12]
  end

  test "a condensation applied to the view, its summary at its offset" do
    condensation =
      PyJSON.object(
        id: "c1",
        source: "environment",
        forgotten_event_ids: ["m1", "a1", "a2", "o1", "o2"],
        summary: "Done so far.",
        summary_offset: 1,
        kind: "Condensation"
      )

    view = Condenser.view(events() ++ [condensation])
    ids = Enum.map(view.events, &PyJSON.Object.get(&1, "id"))
    assert ids == ["sp", "c1-summary", "m2", "a3", "o3", "a4", "o4", "m3"]
    refute view.request?

    assert Condenser.view(events() ++ [condensation, PyJSON.object(kind: "CondensationRequest")]).request?
  end
end
