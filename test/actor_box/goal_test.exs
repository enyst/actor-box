defmodule ActorBox.Conversations.GoalTest do
  use ExUnit.Case, async: true

  alias ActorBox.Conversations.Goal
  alias ActorBox.PyJSON

  # Python's own `_parse_verdict` (openhands.sdk.conversation.goal.judge)
  # on these answers, at 99d282b.
  @verdicts ~S'''
  [["{\"score\": 0.7, \"complete\": false, \"missing\": \"tests\"}", {"score": 0.7, "complete": false, "missing": "tests"}], ["  {\"score\": 2, \"complete\": true}  ", {"score": 1.0, "complete": true, "missing": ""}], ["Verdict: {\"score\": \"0.25\", \"missing\": null} done", {"score": 0.25, "complete": false, "missing": ""}], ["no json here", {"score": 0.0, "complete": false, "missing": "Judge verdict could not be parsed."}], ["{\"score\": \"high\", \"complete\": 1}", {"score": 0.0, "complete": true, "missing": ""}], ["{\"score\": -1}", {"score": 0.0, "complete": false, "missing": ""}], ["{\"score\": 1}", {"score": 1.0, "complete": true, "missing": ""}], ["{\"score\": 0.5, \"complete\": \"no\", \"missing\": [\"a\"]}", {"score": 0.5, "complete": true, "missing": "['a']"}], ["a {\"x\": 1} and {\"score\": 1} b", {"score": 0.0, "complete": false, "missing": "Judge verdict could not be parsed."}], ["[1, 2]", {"score": 0.0, "complete": false, "missing": "Judge verdict could not be parsed."}], ["{\"score\": true, \"complete\": null, \"missing\": 0}", {"score": 1.0, "complete": false, "missing": ""}], ["{\"score\": 1e0, \"complete\": []}", {"score": 1.0, "complete": false, "missing": ""}]]
  '''

  test "the judge's answer read as Python reads it" do
    {:ok, cases} = PyJSON.decode(@verdicts)

    for [raw, want] <- cases do
      assert PyJSON.encode!(Goal.parse_verdict(raw)) == PyJSON.encode!(want), raw
    end
  end

  # Python's resume_goal_loop on these saved statuses: GoalController with
  # int() of the counts, the round at most one short of the cap.
  @resumes ~S'''
  [[{"objective": "o", "iteration": "2", "max_iterations": "2"}, {"ok": [1, 2]}], [{"objective": "o", "iteration": 3, "max_iterations": 2}, {"ok": [1, 2]}], [{"objective": "o", "iteration": " 1 ", "max_iterations": 5.9}, {"ok": [1, 5]}], [{"objective": "o", "iteration": "x", "max_iterations": 3}, {"error": "invalid literal for int() with base 10: 'x'"}], [{"objective": "o", "iteration": 0, "max_iterations": "0"}, {"error": "max_iterations must be >= 1."}], [{"objective": "o", "iteration": "1_0", "max_iterations": 20}, {"ok": [10, 20]}], [{"objective": "o", "iteration": true, "max_iterations": 4}, {"ok": [1, 4]}]]
  '''

  test "a resumed loop's counts read as Python reads them" do
    {:ok, cases} = PyJSON.decode(@resumes)

    for [last, want] <- cases do
      got =
        case Goal.resumed(last) do
          {:ok, c} -> PyJSON.object(ok: [c.iteration, c.max_iterations])
          {:invalid, reason} -> PyJSON.object(error: reason)
        end

      assert PyJSON.encode!(got) == PyJSON.encode!(want), PyJSON.encode!(last)
    end
  end
end
