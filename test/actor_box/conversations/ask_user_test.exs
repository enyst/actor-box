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

  describe "AskUserAction validation, as pydantic's" do
    alias ActorBox.PyJSON
    alias ActorBox.Settings.Model

    defp errors(options) do
      {:error, {:validation, errors}} =
        Model.validate("AskUserAction", PyJSON.object(question: "Pick?", options: options))

      Enum.map(errors, &{&1.type, &1.loc})
    end

    test "a list past the limit is too_long, whatever its items" do
      options = for(l <- ~w(A B C D), do: PyJSON.object(label: l)) ++ [PyJSON.object([])]
      assert errors(options) == [{"too_long", ["options"]}]
    end

    test "an in-range list keeps its item errors" do
      assert errors([PyJSON.object([]), PyJSON.object(label: "B")]) ==
               [{"missing", ["options", 0, "label"]}]
    end
  end
end
