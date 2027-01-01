defmodule ActorBox.Conversations.ReactionsTest do
  use ExUnit.Case, async: true

  alias ActorBox.Conversations.{EventLog, Reactions}
  alias ActorBox.PyJSON

  # Event files are named by uuid.
  @m1 "00000000-0000-4000-8000-0000000000a1"
  @m2 "00000000-0000-4000-8000-0000000000a2"
  @e1 "00000000-0000-4000-8000-0000000000e1"
  @e2 "00000000-0000-4000-8000-0000000000e2"

  defp message(id, text) do
    PyJSON.object(
      id: id,
      timestamp: EventLog.timestamp(),
      source: "agent",
      llm_message:
        PyJSON.object(role: "assistant", content: [PyJSON.object(type: "text", text: text)]),
      kind: "MessageEvent"
    )
  end

  defp edit(id, target, text) do
    PyJSON.object(
      id: id,
      timestamp: EventLog.timestamp(),
      source: "agent",
      target_event_id: target,
      text: text,
      kind: "MessageEditEvent"
    )
  end

  # A conversation folder of its own, outside the repository.
  setup do
    dir =
      Path.join(System.tmp_dir!(), "actor-box-reactions-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  test "a reaction quotes the message as last edited, read back from disk", %{dir: dir} do
    # A saved history: the message, an edit, a later edit, then a new message.
    EventLog.append(dir, message(@m1, "Shared original."), nil, false)
    EventLog.append(dir, edit(@e1, @m1, "First edit."), @m1, false)
    EventLog.append(dir, edit(@e2, @m1, "Edited visible answer."), @e1, false)
    EventLog.append(dir, message(@m2, "Later."), @e2, false)
    EventLog.forget(dir)

    target = message(@m1, "Shared original.")
    walk = EventLog.walk_back(dir, @m2, false, @m1)
    assert Reactions.message_text(walk, target) == "Edited visible answer."
  end

  test "an edit off the active branch does not count", %{dir: dir} do
    EventLog.append(dir, message(@m1, "Shared original."), nil, false)
    # An edit on another branch, then the active one goes on from m1.
    EventLog.append(dir, edit(@e1, @m1, "Elsewhere."), @m1, false)
    EventLog.append(dir, message(@m2, "Later."), @m1, false)

    target = message(@m1, "Shared original.")
    walk = EventLog.walk_back(dir, @m2, false, @m1)
    assert Reactions.message_text(walk, target) == "Shared original."
    # Without edits, the ending is the written text, stripped and cut.
    assert Reactions.text_ending("  " <> String.duplicate("é", 501) <> " ") ==
             {String.duplicate("é", 500), true}
  end
end
