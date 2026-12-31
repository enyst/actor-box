defmodule ActorBox.InboxTest do
  # test/fixtures/inbox_cases.json is the SDK's resolution judge and
  # `ask_line` (scripts/fixtures/gen_inbox_cases.py); the routes and the
  # tags are replayed in agent_run_http_test.exs ("the inbox: ...").
  use ExUnit.Case, async: true

  alias ActorBox.Inbox.{Judge, Turns}
  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  @fixture_path "test/fixtures/inbox_cases.json"
  @external_resource @fixture_path
  {:ok, fixture} = PyJSON.decode(File.read!(@fixture_path))
  @fixture fixture

  defp judgments(%Object{pairs: pairs}), do: Map.new(pairs, fn {k, v} -> {k, v * 1.0} end)

  test "verdicts combine the judgments as the SDK does" do
    for case_ <- Object.get(@fixture, "verdicts") do
      verdict = case_ |> Object.get("judgments") |> judgments() |> Judge.verdict()
      label = PyJSON.encode!(Object.get(case_, "judgments"))
      assert verdict.owed == Object.get(case_, "owed"), label
      assert_in_delta verdict.probability, Object.get(case_, "probability"), 1.0e-12, label
      assert Judge.note(verdict) == Object.get(case_, "note"), label
      assert Judge.needs_user?(verdict) == Object.get(case_, "needs_user"), label
      assert Judge.resolved?(verdict) == Object.get(case_, "resolved"), label
    end
  end

  test "the judge's reply is read as the SDK reads it" do
    for case_ <- Object.get(@fixture, "replies") do
      text = Object.get(case_, "text")

      case Object.get(case_, "judgments") do
        nil -> assert {:error, _} = Judge.parse(text), text
        want -> assert Judge.parse(text) == {:ok, judgments(want)}, text
      end
    end
  end

  test "the judge's state is cut by code points, as the SDK's _clip" do
    # _clip("e\u0301" * 2500): "…" and the last 3,999 code points, which
    # start with a combining accent.
    reply = String.duplicate("e\u0301", 2500)
    prompt = Judge.prompt(%{reply: reply})
    kept = "…\u0301" <> String.duplicate("e\u0301", 1999)
    assert prompt =~ PyJSON.encode!(kept) |> String.trim("\"")
    refute prompt =~ "\"…e\u0301"
  end

  test "ask lines are cut as the server cuts them" do
    for case_ <- Object.get(@fixture, "ask_lines") do
      assert Turns.ask_line(Object.get(case_, "text")) == Object.get(case_, "line"),
             inspect(Object.get(case_, "text"))
    end
  end
end
