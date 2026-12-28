defmodule ActorBox.Conversations.AutoTitleTest do
  # The SDK's title_utils on edge cases, their answers taken from Python
  # (openhands-sdk at the oracle pin): reasoning blocks in any case or left
  # open, and titles cut by code points (a combining accent counts on its
  # own, an emoji once).
  use ExUnit.Case, async: true

  alias ActorBox.Conversations.AutoTitle

  test "strip_reasoning_blocks" do
    assert AutoTitle.strip_reasoning("<THINK>a</think>Title") == "Title"
    assert AutoTitle.strip_reasoning("x<think>never closed") == "x"
    assert AutoTitle.strip_reasoning("<think>a</think>B<think>c</think>D") == "BD"
    assert AutoTitle.strip_reasoning("plain") == "plain"
  end

  test "generate_fallback_title" do
    assert AutoTitle.fallback("  short  ") == "short"
    accented = String.duplicate("e\u0301", 30)
    assert AutoTitle.fallback(accented) == String.duplicate("e\u0301", 23) <> "e..."
    assert AutoTitle.fallback(String.duplicate("😀", 60)) == String.duplicate("😀", 47) <> "..."
    assert AutoTitle.fallback(String.duplicate("a", 50)) == String.duplicate("a", 50)
    assert AutoTitle.fallback(String.duplicate("a", 51)) == String.duplicate("a", 47) <> "..."
  end

  test "extract_message_text" do
    message =
      ActorBox.PyJSON.object(
        role: "user",
        content: [
          ActorBox.PyJSON.object(type: "text", text: " one"),
          ActorBox.PyJSON.object(type: "text", text: "two ")
        ]
      )

    assert AutoTitle.message_text(message) == "one two"
    assert AutoTitle.message_text(ActorBox.PyJSON.object(role: "user", content: [])) == nil
  end
end
