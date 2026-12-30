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
end
