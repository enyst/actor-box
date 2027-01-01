defmodule ActorBox.Conversations.AskUserTest do
  use ExUnit.Case, async: true

  alias ActorBox.Conversations.AskUser

  test "an answer with neither option nor text: pydantic's error, the ask id cut short" do
    # Python's words for this ask id (recorded once; the id is random in a run).
    assert AskUser.no_answer_error("7d984c73-ce3e-4c8a-9a3e-0123456789ab") ==
             "1 validation error for AskUserAnswerEvent\n  Value error, An answer picks an option, gives text, or both. [type=value_error, input_value={'ask_id': '7d984c73-ce3e...el': None, 'text': None}, input_type=dict]\n    For further information visit https://errors.pydantic.dev/2.14/v/value_error"
  end

  test "the message the agent reads for a tap" do
    pending = %{question: "Pick a colour?", labels: ["Red", "Blue"]}

    assert AskUser.answer_text(pending, 1, "  bold ") ==
             "[Answer to your question: \"Pick a colour?\"]\nOption 2: Blue\nbold"

    assert AskUser.answer_text(pending, nil, "Green") ==
             "[Answer to your question: \"Pick a colour?\"]\nGreen"
  end
end
