defmodule ActorBox.LLM.ClientTest do
  # The SDK's retry policy and answer checks, beyond what the recorded runs
  # (test/fixtures/agent_run_http.json) cover: the attempt count for
  # `num_retries` 0 and 3, the temperature after a no-response answer, the
  # metering of every answered attempt (each reported as it is answered,
  # before the retry wait), and the Chat Completions message and answer
  # shapes (blank parts, `reasoning_content`, thinking blocks, no choices,
  # streamed content).
  use ExUnit.Case, async: true

  @moduletag :capture_log

  alias ActorBox.LLM.{Call, ChatCompletions, Client, Error, Response}
  alias ActorBox.PyJSON
  alias ActorBox.Test.FakeLLM

  defp reply(content, opts \\ []) do
    message =
      [role: "assistant", content: content] ++
        if(opts[:reasoning], do: [reasoning_content: opts[:reasoning]], else: []) ++
        if(opts[:thinking], do: [thinking_blocks: opts[:thinking]], else: [])

    choices =
      if opts[:choices] == false,
        do: [],
        else: [
          PyJSON.object(
            index: 0,
            message: PyJSON.object(message),
            finish_reason: opts[:finish] || "stop"
          )
        ]

    PyJSON.object(
      json:
        PyJSON.object(
          id: "chatcmpl-#{System.unique_integer([:positive])}",
          choices: choices,
          usage: PyJSON.object(prompt_tokens: opts[:prompt] || 100, completion_tokens: 5)
        )
    )
  end

  defp call(fake, extra) do
    llm =
      PyJSON.object(
        [
          model: "openai/fake-model",
          base_url: fake.url <> "/v1",
          api_key: "sk-test",
          retry_min_wait: 0,
          retry_max_wait: 0,
          retry_multiplier: 0.0
        ] ++ extra
      )

    %Call{
      llm: llm,
      messages: [%{role: "user", content: [%{type: "text", text: "hi", cache_prompt: false}]}]
    }
  end

  defp run(script, extra) do
    fake = FakeLLM.start(script)

    try do
      result = Client.generate(call(fake, extra))
      bodies = for r <- FakeLLM.requests(fake), do: elem(PyJSON.decode(r.body), 1)
      {result, bodies}
    after
      FakeLLM.stop(fake)
    end
  end

  defp temperature(body), do: PyJSON.Object.get(body, "temperature")

  test "num_retries 0 is a single attempt, as 1 is" do
    for n <- [0, 1] do
      {result, bodies} = run([reply(""), reply("text")], num_retries: n)
      assert {:error, %Error{kind: :no_response, answered: [_]}} = result
      assert length(bodies) == 1
    end
  end

  test "num_retries counts the attempts in all, each answer metered in order" do
    {result, bodies} =
      run(
        [reply("", prompt: 1), reply("", prompt: 2), reply("", prompt: 3), reply("never")],
        num_retries: 3
      )

    assert {:error, %Error{kind: :no_response, answered: answered}} = result
    assert length(bodies) == 3
    assert Enum.map(answered, fn {r, _} -> r.usage.prompt_tokens end) == [1, 2, 3]

    {result, _} = run([reply("", prompt: 1), reply("ok", prompt: 2)], num_retries: 3)
    assert {:ok, %Response{content: "ok"}, info, metered} = result
    assert Enum.map(metered, fn {r, _} -> r.usage.prompt_tokens end) == [1, 2]
    assert {_, ^info} = List.last(metered)
  end

  test "temperature 0 becomes 1.0 after no response, and stays; others are kept" do
    {_, bodies} = run([reply(""), reply(""), reply("ok")], num_retries: 3, temperature: 0.0)
    assert Enum.map(bodies, &temperature/1) == [0.0, 1.0, 1.0]

    {_, bodies} = run([reply(""), reply("ok")], num_retries: 2, temperature: 0.5)
    assert Enum.map(bodies, &temperature/1) == [0.5, 0.5]

    {_, bodies} = run([reply(""), reply("ok")], num_retries: 2)
    assert Enum.map(bodies, &temperature/1) == [nil, nil]

    # A server error is retried at the same temperature.
    error = PyJSON.object(status: 503, json: PyJSON.object(error: "busy"))
    {_, bodies} = run([error, reply("ok")], num_retries: 2, temperature: 0.0)
    assert Enum.map(bodies, &temperature/1) == [0.0, 0.0]
  end

  test "an authentication failure is not retried and keeps the earlier answers" do
    denied = PyJSON.object(status: 401, json: PyJSON.object(error: "bad key"))
    {result, bodies} = run([reply("", prompt: 7), denied, reply("never")], num_retries: 5)
    assert {:error, %Error{kind: :auth, answered: [{%Response{usage: usage}, _}]}} = result
    assert usage.prompt_tokens == 7
    assert length(bodies) == 2
  end

  test "no choices is no response, with its own message" do
    {result, _} = run([reply("", choices: false)], num_retries: 1)
    assert {:error, %Error{kind: :no_response, message: message, answered: [_]}} = result
    assert message =~ ~r/^Response choices is less than 1\. Response: ModelResponse\(/
  end

  test "reasoning alone, or an empty answer cut off by the token cap, is an answer" do
    {result, _} = run([reply(nil, reasoning: "hmm")], num_retries: 1)
    assert {:ok, %Response{content: nil, reasoning_content: "hmm"}, _, [_]} = result

    {result, _} = run([reply("", finish: "length")], num_retries: 1)
    assert {:ok, %Response{content: "", finish_reason: "length"}, _, [_]} = result
  end

  test "streamed reasoning deltas are joined" do
    chunk = fn delta ->
      PyJSON.object(id: "s", choices: [PyJSON.object(index: 0, delta: PyJSON.object(delta))])
    end

    events =
      [chunk.(content: ""), chunk.(reasoning_content: "a "), chunk.(reasoning_content: "b")]
      |> Enum.map(&PyJSON.encode!/1)

    assert {:ok, %Response{content: "", reasoning_content: "a b"}} =
             ChatCompletions.parse_stream(nil, events)
  end

  test "a message's blank parts are dropped, and reasoning sent only where the model takes it" do
    part = fn text, cache -> %{type: "text", text: text, cache_prompt: cache} end

    assert PyJSON.encode!(
             ChatCompletions.message(%{role: "assistant", content: [part.("", false)]})
           ) == ~s({"content":"","role":"assistant"})

    message = %{
      role: "user",
      content: [part.("a", false), part.(" ", true)],
      reasoning_content: "why"
    }

    assert PyJSON.encode!(ChatCompletions.message(message)) ==
             ~s({"content":[{"type":"text","text":"a","cache_control":{"type":"ephemeral"}}],"role":"user"})

    features = PyJSON.object(send_reasoning_content: true)

    assert PyJSON.encode!(
             ChatCompletions.message(%{message | role: "assistant", content: []}, features)
           ) == ~s({"content":"","role":"assistant","reasoning_content":"why"})
  end

  test "each answer is reported as it comes, before the retry wait" do
    fake = FakeLLM.start([reply("", prompt: 900), reply("text", prompt: 700)])
    test = self()

    try do
      llm_call = call(fake, num_retries: 2)

      llm =
        llm_call.llm
        |> PyJSON.Object.put("retry_min_wait", 1)
        |> PyJSON.Object.put("retry_max_wait", 1)

      llm_call = %{llm_call | llm: llm}

      on_answer = fn response, _info ->
        send(test, {:answered, response.usage.prompt_tokens, System.monotonic_time(:millisecond)})
      end

      started = System.monotonic_time(:millisecond)

      assert {:ok, %Response{content: "text"}, _, [_, _]} =
               Client.generate(llm_call, on_answer: on_answer)

      assert_received {:answered, 900, first}
      assert_received {:answered, 700, second}
      # The first answer was reported before the one-second wait, not at the end.
      assert first - started < 900
      assert second - first >= 900
    after
      FakeLLM.stop(fake)
    end
  end

  test "thinking blocks alone are an answer, kept as the SDK's blocks" do
    blocks = [
      PyJSON.object(type: "thinking", thinking: "t", signature: "s", index: 0),
      PyJSON.object(type: "redacted_thinking", data: "d"),
      PyJSON.object(type: "thinking", thinking: "u")
    ]

    {result, _} = run([reply(nil, thinking: blocks)], num_retries: 1)
    assert {:ok, %Response{content: nil, thinking_blocks: got}, _, [_]} = result

    assert PyJSON.encode!(got) ==
             ~s([{"type":"thinking","thinking":"t","signature":"s"},) <>
               ~s({"type":"redacted_thinking","data":"d"},) <>
               ~s({"type":"thinking","thinking":"u","signature":null}])

    {result, _} = run([reply(nil, thinking: [PyJSON.object(type: "thinking")])], num_retries: 1)
    assert {:error, %Error{kind: :malformed}} = result
  end

  test "an assistant message sends its thinking blocks after the role" do
    blocks = [
      PyJSON.object(type: "thinking", thinking: "t"),
      PyJSON.object(type: "redacted_thinking", data: "d")
    ]

    message = %{role: "assistant", content: [], thinking_blocks: blocks, reasoning_content: "r"}

    assert PyJSON.encode!(
             ChatCompletions.message(message, PyJSON.object(send_reasoning_content: true))
           ) ==
             ~s({"content":"","role":"assistant","thinking_blocks":[{"type":"thinking","thinking":"t","signature":null},) <>
               ~s({"type":"redacted_thinking","data":"d"}],"reasoning_content":"r"})

    assert PyJSON.encode!(ChatCompletions.message(%{message | role: "user"})) ==
             ~s({"content":"","role":"user"})
  end

  test "a stream with no content delta has blank content, unless it calls a tool" do
    chunk = fn delta ->
      PyJSON.object(id: "s", choices: [PyJSON.object(index: 0, delta: PyJSON.object(delta))])
    end

    events = Enum.map([chunk.(role: "assistant")], &PyJSON.encode!/1)
    assert {:ok, %Response{content: ""}} = ChatCompletions.parse_stream(nil, events)

    call = PyJSON.object(index: 0, id: "c", function: PyJSON.object(name: "f", arguments: "{}"))
    events = Enum.map([chunk.(role: "assistant"), chunk.(tool_calls: [call])], &PyJSON.encode!/1)

    assert {:ok, %Response{content: nil, tool_calls: [_]}} =
             ChatCompletions.parse_stream(nil, events)

    # Thinking blocks in deltas never reach the answer (LiteLLM drops them).
    block = PyJSON.object(type: "thinking", thinking: "t", signature: "s")

    events =
      Enum.map([chunk.(role: "assistant"), chunk.(thinking_blocks: [block])], &PyJSON.encode!/1)

    assert {:ok, %Response{content: "", thinking_blocks: []}} =
             ChatCompletions.parse_stream(nil, events)
  end
end
