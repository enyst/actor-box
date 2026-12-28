defmodule ActorBox.LLM.ChatCompletionsAnswerTest do
  # The 2xx answers LiteLLM refuses, with the text it gives them (recorded
  # from the pinned litellm: litellm.acompletion for the agent's path,
  # litellm.completion for the title's).
  use ExUnit.Case, async: true

  alias ActorBox.LLM.{Call, ChatCompletions, Error}
  alias ActorBox.PyJSON

  @prefix "litellm.InternalServerError: InternalServerError: OpenAIException - "

  defp detail(body, sync \\ false) do
    call = %Call{llm: PyJSON.object(model: "openai/fake"), sync: sync}

    assert {:error, %Error{kind: :server, status: 500} = error} =
             ChatCompletions.parse(call, body)

    assert Error.retryable?(error)
    String.replace_prefix(error.message, @prefix, "")
  end

  test "bodies that do not decode" do
    assert detail("not json at all") == "Expecting value: line 1 column 1 (char 0)"

    assert detail(<<0xFF>>) ==
             "'utf-8' codec can't decode byte 0xff in position 0: invalid start byte"

    assert detail(~s({"a": 1}) <> <<0xFF>> <> "}") ==
             "'utf-8' codec can't decode byte 0xff in position 8: invalid start byte"

    assert detail("not json at all", true) ==
             "error - Expecting value: line 1 column 1 (char 0), Received response - " <>
               "<APIResponse [200 OK] type=<class 'openai.types.chat.chat_completion.ChatCompletion'>>, " <>
               "Type of response - <class 'openai._legacy_response.LegacyAPIResponse'>"
  end

  test "a UTF-16 or UTF-32 completion decodes, with or without a BOM" do
    json = ~s({"choices":[{"index":0,"message":{"role":"assistant","content":"ok"}}]})
    call = %Call{llm: PyJSON.object(model: "openai/fake")}

    for body <- [
          <<0xFF, 0xFE>> <> :unicode.characters_to_binary(json, :utf8, {:utf16, :little}),
          :unicode.characters_to_binary(json, :utf8, {:utf16, :big}),
          :unicode.characters_to_binary(json, :utf8, {:utf32, :little})
        ] do
      assert {:ok, %{content: "ok"}} = ChatCompletions.parse(call, body)
    end
  end

  test "JSON that is not a completion" do
    assert detail("[]") ==
             "Empty or invalid response from LLM endpoint. Received: []. Check the reverse proxy or model server configuration."

    assert detail(~s("hi")) ==
             "Empty or invalid response from LLM endpoint. Received: 'hi'. Check the reverse proxy or model server configuration."

    assert detail(~s({"choices":"invalid"})) ==
             "litellm.APIError: LiteLLM: provider returned 'choices' that is not a list (str). Raw keys: ['choices']"

    assert detail(~s({"id":"x"})) ==
             "litellm.APIError: LiteLLM: provider returned a response with no 'choices'. Raw keys: ['id']"

    assert detail(~s({"choices":[1]})) =~ "Invalid response object"
  end
end
