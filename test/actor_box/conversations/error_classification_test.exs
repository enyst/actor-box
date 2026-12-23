defmodule ActorBox.Conversations.ErrorClassificationTest do
  use ExUnit.Case, async: true

  alias ActorBox.Conversations.ErrorClassification
  alias ActorBox.PyJSON
  alias ActorBox.Settings.Model

  # (code, detail) pairs across every branch of the SDK's classify_error.
  @cases [
    {"LLMAuthenticationError", "rate limit"},
    {"ACPAuthRequired", ""},
    {"LLMRateLimitError", "Rate limited; retry later"},
    {"MaxBudgetReached", ""},
    {"LLMBadRequestError", "timeout"},
    {"LLMContextWindowExceedError", ""},
    {"MaxIterationsReached", ""},
    {"KeyError", "unauthorized"},
    {"OpenAIError", "Error code: 401 - Invalid API key"},
    {"Exception", "Insufficient Balance on the account"},
    {"APIError", "Error code: 429"},
    {"Weird", "Model Not Found: gpt-9"},
    {"Weird", "Connection error."},
    {"Weird", "Error code: 503"},
    {"Weird", "duplicate tool names"},
    {"HTTPStatusError", "something else"},
    {"Weird", "STRASSE"},
    {"Weird", ""}
  ]

  test "a saved ConversationErrorEvent without classification is classified on read" do
    data =
      PyJSON.object(
        id: "e1",
        timestamp: "2026-01-01T00:00:00",
        source: "environment",
        code: "LLMRateLimitError",
        detail: "Rate limited; retry later",
        kind: "ConversationErrorEvent"
      )

    {:ok, event} = Model.validate("Event", data, %{})
    dumped = Model.dump(Model.get(event, "classification"), :plaintext)

    assert dumped ==
             PyJSON.object(
               kind: "rate_limit",
               retryable: true,
               user_action: "retry",
               error_id: nil
             )
  end

  @tag :python
  test "live: classify_error answers alike" do
    python = System.fetch_env!("ACTOR_BOX_PYTHON")

    script = """
    import json, sys
    from openhands.sdk.event.error_classification import classify_error
    cases = json.loads(sys.stdin.read())
    out = [classify_error(c, d) for c, d in cases]
    print(json.dumps([[r.kind.value, r.retryable, r.user_action] for r in out]))
    sys.stdout.flush()
    """

    path = Path.join(System.tmp_dir!(), "classify_#{System.unique_integer([:positive])}.py")
    File.write!(path, script)
    input = path <> ".json"
    File.write!(input, JSON.encode!(Enum.map(@cases, &Tuple.to_list/1)))

    {out, 0} =
      System.cmd("sh", ["-c", "#{python} -I #{path} < #{input}"],
        env: [{"OPENHANDS_SUPPRESS_BANNER", "1"}],
        cd: System.tmp_dir!()
      )

    theirs = out |> String.split("\n", trim: true) |> List.last() |> JSON.decode!()

    ours =
      Enum.map(@cases, fn {code, detail} ->
        Tuple.to_list(ErrorClassification.classify(code, detail))
      end)

    assert ours == theirs
  end
end
