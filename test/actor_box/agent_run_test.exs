defmodule ActorBox.AgentRunTest do
  # What the recorded runs (agent_run_http_test.exs) do not show: failed
  # calls, a call to a tool that is not ported, a second run refused while one is
  # going, a message sent with `run` during a run, the lease held for the
  # run, and pydantic's float format in the files.
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import Plug.Test

  alias ActorBox.Conversations.{EventLog, Run}
  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Test.FakeLLM

  @key "qa-run-unit-key"
  @id "c0ffee09-0000-4000-8000-000000000009"
  @hex "c0ffee09000040008000000000000009"

  setup do
    previous = ActorBox.Config.current()
    previous_dir = System.get_env("OH_PERSISTENCE_DIR")

    root =
      Path.join(
        System.tmp_dir!(),
        "actor-box-run-unit-#{Base.encode32(:crypto.strong_rand_bytes(5), case: :lower)}"
      )

    File.mkdir_p!(Path.join(root, "conversations"))
    System.put_env("OH_PERSISTENCE_DIR", Path.join(root, "persist"))

    File.write!(
      root <> "-config.json",
      JSON.encode!(%{session_api_keys: [@key], enable_browser: false})
    )

    ActorBox.Config.put(
      ActorBox.Config.load(
        %{"OH_CONVERSATIONS_PATH" => Path.join(root, "conversations")},
        root <> "-config.json"
      )
    )

    ActorBox.Conversations.Catalog.reset()
    ActorBox.Conversations.Loaded.reset()

    on_exit(fn ->
      ActorBox.Config.put(previous)

      if previous_dir,
        do: System.put_env("OH_PERSISTENCE_DIR", previous_dir),
        else: System.delete_env("OH_PERSISTENCE_DIR")

      ActorBox.Conversations.Catalog.reset()
      ActorBox.Conversations.Loaded.reset()
    end)

    %{root: root, conv_dir: Path.join([root, "conversations", @hex])}
  end

  test "a failing model ends the run in error with the SDK's class name", ctx do
    fake = FakeLLM.start([PyJSON.object(status: 400, json: PyJSON.object(error: "bad"))])
    create(ctx, fake, "Hi.", num_retries: 0)
    wait(ctx)
    [error] = kinds(ctx, "ConversationErrorEvent")
    assert Object.get(error, "code") == "LLMBadRequestError"
    assert Object.get(error, "detail") =~ "HTTP 400"
    assert status(ctx) == "error"
    FakeLLM.stop(fake)
  end

  test "a rejected key says so, as the SDK does", ctx do
    fake = FakeLLM.start([PyJSON.object(status: 401, json: PyJSON.object(error: "no"))])
    create(ctx, fake, "Hi.", num_retries: 0)
    wait(ctx)
    [error] = kinds(ctx, "ConversationErrorEvent")
    assert Object.get(error, "code") == "LLMAuthenticationError"
    assert Object.get(error, "detail") == "Your LLM API key appears to be invalid or has expired."
    FakeLLM.stop(fake)
  end

  # LiteLLM's status branch, then the SDK's map_provider_exception
  # (litellm_core_utils/exception_mapping_utils.py, sdk/llm/exceptions).
  defp error_reply(status, message),
    do:
      PyJSON.object(
        status: status,
        json: PyJSON.object(error: PyJSON.object(message: message, type: "x"))
      )

  @fast_retries [num_retries: 2, retry_min_wait: 0, retry_max_wait: 0, retry_multiplier: 0]

  test "a 408 is LiteLLM's Timeout: retried, then LLMTimeoutError", ctx do
    fake = FakeLLM.start([error_reply(408, "slow"), error_reply(408, "slow")])
    create(ctx, fake, "Hi.", @fast_retries)
    wait(ctx)
    [error] = kinds(ctx, "ConversationErrorEvent")
    assert Object.get(error, "code") == "LLMTimeoutError"
    assert Object.get(error, "detail") == "litellm.Timeout: Timeout Error: OpenAIException - slow"
    assert length(FakeLLM.requests(fake)) == 2
    FakeLLM.stop(fake)
  end

  test "a neutral 403 stays LiteLLM's APIError, not retried", ctx do
    fake = FakeLLM.start([error_reply(403, "not for you"), error_reply(403, "not for you")])
    create(ctx, fake, "Hi.", @fast_retries)
    wait(ctx)
    [error] = kinds(ctx, "ConversationErrorEvent")
    assert Object.get(error, "code") == "APIError"

    assert Object.get(error, "detail") ==
             "litellm.APIError: APIError: OpenAIException - not for you"

    assert length(FakeLLM.requests(fake)) == 1
    FakeLLM.stop(fake)
  end

  test "a 403 stays an APIError even when its text reads as an auth failure", ctx do
    fake = FakeLLM.start([error_reply(403, "Access denied for this key")])
    create(ctx, fake, "Hi.", @fast_retries)
    wait(ctx)
    [error] = kinds(ctx, "ConversationErrorEvent")
    assert Object.get(error, "code") == "APIError"
    FakeLLM.stop(fake)
  end

  test "a 400 whose text reads as an authentication failure is one", ctx do
    fake = FakeLLM.start([error_reply(400, "Invalid API key provided")])
    create(ctx, fake, "Hi.", @fast_retries)
    wait(ctx)
    [error] = kinds(ctx, "ConversationErrorEvent")
    assert Object.get(error, "code") == "LLMAuthenticationError"
    FakeLLM.stop(fake)
  end

  test "a 409 is a transient status: retried", ctx do
    fake =
      FakeLLM.start([
        error_reply(409, "busy"),
        completion(PyJSON.object(role: "assistant", content: "Fine."))
      ])

    create(ctx, fake, "Hi.", @fast_retries)
    wait(ctx)
    assert kinds(ctx, "ConversationErrorEvent") == []
    assert length(FakeLLM.requests(fake)) == 2
    FakeLLM.stop(fake)
  end

  test "a 501 is a transient status: retried", ctx do
    fake =
      FakeLLM.start([
        error_reply(501, "busy"),
        completion(PyJSON.object(role: "assistant", content: "Fine."))
      ])

    create(ctx, fake, "Hi.", @fast_retries)
    wait(ctx)
    assert kinds(ctx, "ConversationErrorEvent") == []
    assert length(FakeLLM.requests(fake)) == 2
    FakeLLM.stop(fake)
  end

  test "a content-filter block nudges the model and the run goes on", ctx do
    fake =
      FakeLLM.start([
        error_reply(400, "Output blocked by content filtering"),
        completion(PyJSON.object(role: "assistant", content: "Fine."))
      ])

    create(ctx, fake, "Hi.", @fast_retries)
    wait(ctx)
    assert kinds(ctx, "ConversationErrorEvent") == []
    assert length(FakeLLM.requests(fake)) == 2
    assert status(ctx) == "finished"

    [_first, nudge, _reply] = kinds(ctx, "MessageEvent")
    assert Object.get(nudge, "source") == "user"
    [text] = nudge |> Object.get("llm_message") |> Object.get("content")
    assert Object.get(text, "text") =~ "blocked by the model's content filter"
    FakeLLM.stop(fake)
  end

  test "a 200 that is not JSON is a server error: retried", ctx do
    fake =
      FakeLLM.start([
        PyJSON.object(raw: "not json at all"),
        PyJSON.object(raw: "not json at all")
      ])

    create(ctx, fake, "Hi.", @fast_retries)
    wait(ctx)
    [error] = kinds(ctx, "ConversationErrorEvent")
    assert Object.get(error, "code") == "LLMServiceUnavailableError"

    assert Object.get(error, "detail") ==
             "litellm.InternalServerError: InternalServerError: OpenAIException - " <>
               "Expecting value: line 1 column 1 (char 0)"

    assert length(FakeLLM.requests(fake)) == 2
    FakeLLM.stop(fake)
  end

  for {name, raw} <- [
        {"not JSON", "not json at all"},
        {"not UTF-8", <<0xFF>>},
        {"a list", "[]"},
        {"choices that are not a list", ~s({"choices":"invalid"})},
        {"no choices", ~s({"id":"x"})},
        {"a choice without a message", ~s({"choices":[{"index":0}]})}
      ] do
    test "a 200 that is #{name}, then a reply: retried, finishes", ctx do
      fake =
        FakeLLM.start([
          PyJSON.object(raw: unquote(raw)),
          completion(PyJSON.object(role: "assistant", content: "Fine."))
        ])

      create(ctx, fake, "Hi.", @fast_retries)
      wait(ctx)
      assert kinds(ctx, "ConversationErrorEvent") == []
      assert status(ctx) == "finished"
      assert length(FakeLLM.requests(fake)) == 2
      FakeLLM.stop(fake)
    end
  end

  test "a completion after a UTF-8 BOM is fine", ctx do
    reply = completion(PyJSON.object(role: "assistant", content: "Fine."))
    raw = <<0xEF, 0xBB, 0xBF>> <> PyJSON.encode!(Object.get(reply, "json"))
    fake = FakeLLM.start([PyJSON.object(raw: raw)])
    create(ctx, fake, "Hi.", @fast_retries)
    wait(ctx)
    assert status(ctx) == "finished"
    assert length(FakeLLM.requests(fake)) == 1
    FakeLLM.stop(fake)
  end

  test "an exhausted quota is not retried", ctx do
    reply =
      PyJSON.object(
        status: 429,
        json:
          PyJSON.object(
            error: PyJSON.object(message: "You exceeded your quota", code: "insufficient_quota")
          )
      )

    fake = FakeLLM.start([reply, reply])
    create(ctx, fake, "Hi.", @fast_retries)
    wait(ctx)
    [error] = kinds(ctx, "ConversationErrorEvent")
    assert Object.get(error, "code") == "LLMRateLimitError"
    assert length(FakeLLM.requests(fake)) == 1
    FakeLLM.stop(fake)
  end

  test "a call to a tool actor-box does not run yet ends the run, metered", ctx do
    call =
      PyJSON.object(
        id: "call_1",
        type: "function",
        function:
          PyJSON.object(name: "switch_llm", arguments: ~s({"profile_name":"x","reason":"y"}))
      )

    reply =
      completion(PyJSON.object(role: "assistant", content: nil, tool_calls: [call]), "tool_calls")

    fake = FakeLLM.start([reply])
    create(ctx, fake, "Switch.")
    wait(ctx)
    [error] = kinds(ctx, "ConversationErrorEvent")
    assert Object.get(error, "code") == "NotImplementedError"
    assert Object.get(error, "detail") =~ "executing the switch_llm tool"
    assert kinds(ctx, "ActionEvent") == []
    # The call was made: its tokens are counted.
    assert [_] =
             kinds(ctx, "ConversationStateUpdateEvent")
             |> Enum.filter(&(Object.get(&1, "key") == "stats"))

    FakeLLM.stop(fake)
  end

  # ParallelToolExecutor._run_safe: whatever an executor raises, throws or
  # exits with becomes an internal error for that call; its sibling still
  # runs, the model reads both results in order, and the turn finishes.
  for {kind, fault} <- [
        raise: quote(do: fn -> raise "boom" end),
        throw: quote(do: fn -> throw(:boom) end),
        exit: quote(do: fn -> exit(:boom) end)
      ] do
    test "a tool that #{kind}s gives an internal error and the turn goes on", ctx do
      Application.put_env(:actor_box, :tool_faults, %{"think" => unquote(fault)})
      on_exit(fn -> Application.delete_env(:actor_box, :tool_faults) end)

      calls = [
        PyJSON.object(
          id: "call_1",
          type: "function",
          function: PyJSON.object(name: "think", arguments: ~s({"thought":"Hmm."}))
        ),
        PyJSON.object(
          id: "call_2",
          type: "function",
          function: PyJSON.object(name: "task_tracker", arguments: ~s({"command":"view"}))
        )
      ]

      fake =
        FakeLLM.start([
          completion(
            PyJSON.object(role: "assistant", content: nil, tool_calls: calls),
            "tool_calls"
          ),
          completion(PyJSON.object(role: "assistant", content: "Done."))
        ])

      create(ctx, fake, "Think, then look.", [], ["think", "task_tracker"])
      wait(ctx)

      assert status(ctx) == "finished"
      [error] = kinds(ctx, "AgentErrorEvent")
      assert Object.get(error, "tool_call_id") == "call_1"
      classification = Object.get(error, "classification")
      assert Object.get(classification, "kind") == "internal"
      assert Object.get(classification, "retryable") == false
      assert Object.get(error, "error") =~ "Error executing tool 'think': "
      [observation] = kinds(ctx, "ObservationEvent")
      assert Object.get(observation, "tool_call_id") == "call_2"

      [_, second] = FakeLLM.requests(fake)
      {:ok, body} = PyJSON.decode(second.body)

      assert [{"call_1", error_text}, {"call_2", _}] =
               for(
                 message <- Object.get(body, "messages"),
                 Object.get(message, "role") == "tool",
                 do: {Object.get(message, "tool_call_id"), Object.get(message, "content")}
               )

      assert inspect(error_text) =~ "Error executing tool 'think'"

      assert [message] =
               kinds(ctx, "MessageEvent") |> Enum.filter(&(Object.get(&1, "source") == "agent"))

      assert message |> Object.get("llm_message") |> Object.get("content") |> inspect() =~ "Done."
      FakeLLM.stop(fake)
    end
  end

  # Python's step holds the state lock while its tools run, but the event
  # history is read without it: a writer's search answers during a long
  # terminal command, as the status read does.
  @tag :tmux
  @tag timeout: 120_000
  test "the event history answers while a terminal command runs", ctx do
    on_exit(fn -> ActorBox.Tools.Terminal.Sessions.close_all() end)

    call =
      PyJSON.object(
        id: "call_sleep",
        type: "function",
        function:
          PyJSON.object(
            name: "terminal",
            arguments: PyJSON.encode!(PyJSON.object(command: "sleep 4 && echo slept"))
          )
      )

    calls = PyJSON.object(role: "assistant", content: nil, tool_calls: [call])
    done = PyJSON.object(role: "assistant", content: "Slept.")
    fake = FakeLLM.start([completion(calls, "tool_calls"), completion(done)])
    create(ctx, fake, "Sleep a while.")

    wait_for(fn -> kinds(ctx, "ActionEvent") != [] end)
    Process.sleep(500)
    assert Run.running?(ctx.conv_dir)

    for path <- ["/events/search?limit=1", "/events/count", "/events/search?kind=ActionEvent"] do
      started = System.monotonic_time(:millisecond)
      {code, answer} = get("/api/conversations/#{@hex}" <> path)
      elapsed = System.monotonic_time(:millisecond) - started
      assert code == 200, "#{path}: #{inspect(answer)}"
      assert elapsed < 1500, "#{path} took #{elapsed} ms during the command"
    end

    {200, page} = get("/api/conversations/#{@hex}/events/search?kind=ActionEvent")
    assert [action] = Object.get(page, "items")
    assert Object.get(action, "tool_call_id") == "call_sleep"
    # Still during the command: its observation is not logged yet.
    assert Run.running?(ctx.conv_dir)
    assert kinds(ctx, "ObservationEvent") == []

    wait(ctx)
    assert [observation] = kinds(ctx, "ObservationEvent")
    assert PyJSON.encode!(observation) =~ "slept"
    assert status(ctx) == "finished"
    FakeLLM.stop(fake)
  end

  test "a run holds the lease; /run while it goes is 409; a message with run starts another",
       ctx do
    gated =
      Object.put(completion(PyJSON.object(role: "assistant", content: "One.")), "gate", true)

    fake = FakeLLM.start([gated, completion(PyJSON.object(role: "assistant", content: "Two."))])
    create(ctx, fake, "First.")
    Process.sleep(300)
    assert Run.running?(ctx.conv_dir)
    assert File.exists?(Path.join(ctx.conv_dir, "owner_lease.json"))

    assert {409, answer} = post("/api/conversations/#{@hex}/run", nil)

    assert Object.get(answer, "detail") ==
             "Conversation already running. Wait for completion or pause first."

    message =
      PyJSON.object(
        role: "user",
        content: [PyJSON.object(type: "text", text: "Second.")],
        run: true
      )

    assert {200, _} = post("/api/conversations/#{@hex}/events", message)

    FakeLLM.release(fake)
    wait(ctx)

    texts =
      for e <- kinds(ctx, "MessageEvent"),
          do:
            e |> Object.get("llm_message") |> Object.get("content") |> hd() |> Object.get("text")

    assert texts == ["First.", "Second.", "One.", "Two."]
    assert length(FakeLLM.requests(fake)) == 2
    assert status(ctx) == "finished"
    # Still loaded with events this server has not saved: held, as Python
    # holds a loaded conversation's lease, until it is closed.
    assert File.exists?(Path.join(ctx.conv_dir, "owner_lease.json"))
    ActorBox.Conversations.Loaded.shutdown()
    refute File.exists?(Path.join(ctx.conv_dir, "owner_lease.json"))
    FakeLLM.stop(fake)
  end

  test "an unknown conversation's message is 404 before its body is read; a bad id is 422 with both" do
    assert {404, answer} =
             post(
               "/api/conversations/#{String.duplicate("f", 32)}/events",
               PyJSON.object(role: 1)
             )

    assert Object.get(answer, "detail") ==
             "Conversation not found: ffffffff-ffff-ffff-ffff-ffffffffffff"

    assert {422, answer} = post("/api/conversations/nope/events", PyJSON.object(role: 1))
    assert length(Object.get(answer, "detail")) == 2
  end

  test "a conversation stored as running (a crash mid-run) is loaded as error", ctx do
    fake = FakeLLM.start([completion(PyJSON.object(role: "assistant", content: "Hi."))])
    create(ctx, fake, "Hello.")
    wait(ctx)
    path = Path.join(ctx.conv_dir, "base_state.json")
    {:ok, state} = PyJSON.decode(File.read!(path))
    File.write!(path, PyJSON.encode!(Object.put(state, "execution_status", "running")))
    ActorBox.Conversations.Loaded.reset()
    ActorBox.Conversations.Catalog.reset()

    assert :ok = ActorBox.Conversations.Lifecycle.recover_running_conversations()
    assert status(ctx) == "error"
    last = ctx.conv_dir |> EventLog.read() |> List.last()
    assert Object.get(last, "key") == "execution_status" and Object.get(last, "value") == "error"
    FakeLLM.stop(fake)
  end

  test "floats are written as pydantic writes them" do
    for {value, text} <- [
          {1.0e-6, "1e-6"},
          {1.5e-5, "0.000015"},
          {1.0e-5, "0.00001"},
          {0.000906, "0.000906"},
          {1.0e16, "1e+16"},
          {1.0e15, "1000000000000000.0"},
          {2.5e-10, "2.5e-10"},
          {100.0, "100.0"},
          {-1.0e-7, "-1e-7"}
        ] do
      assert PyJSON.pydantic_float(value) == text
    end
  end

  test "streamed text counts as activity for idle_time, at most every 30 s", ctx do
    chunk = fn delta, finish ->
      PyJSON.object(
        id: "chatcmpl-unit",
        object: "chat.completion.chunk",
        created: 1_700_000_000,
        model: "fake-model",
        choices: [PyJSON.object(index: 0, delta: delta, finish_reason: finish)]
      )
    end

    steps = [
      "wait",
      chunk.(PyJSON.object(role: "assistant", content: "Hel"), nil),
      "wait",
      chunk.(PyJSON.object(content: "lo."), nil),
      "wait",
      chunk.(PyJSON.object([]), "stop")
    ]

    fake = FakeLLM.start([PyJSON.object(sse_steps: steps)])
    create(ctx, fake, "Hi.", stream: true)
    wait_for(fn -> FakeLLM.requests(fake) != [] end)

    # Held before the first chunk: nothing marks the clock.
    Process.sleep(1100)
    assert idle_time() >= 1.0

    # The first text resets it while the reply is still open.
    FakeLLM.release(fake)
    wait_for(fn -> idle_time() == 0.0 end)
    assert Run.running?(ctx.conv_dir)

    # More text within 30 s is throttled.
    Process.sleep(1100)
    FakeLLM.release(fake)
    Process.sleep(200)
    assert idle_time() >= 1.0

    FakeLLM.release(fake)
    wait(ctx)
    [reply] = kinds(ctx, "MessageEvent") |> Enum.filter(&(Object.get(&1, "source") == "agent"))

    assert [%{"text" => "Hello."}] =
             reply
             |> Object.get("llm_message")
             |> Object.get("content")
             |> Enum.map(&Map.new(&1.pairs))

    FakeLLM.stop(fake)
  end

  defp idle_time do
    {200, info} = get("/server_info")
    Object.get(info, "idle_time")
  end

  ## Helpers

  defp completion(message, finish \\ "stop") do
    PyJSON.object(
      json:
        PyJSON.object(
          id: "chatcmpl-unit",
          object: "chat.completion",
          created: 1_700_000_000,
          model: "fake-model",
          choices: [PyJSON.object(index: 0, message: message, finish_reason: finish)],
          usage: PyJSON.object(prompt_tokens: 10, completion_tokens: 2, total_tokens: 12)
        )
    )
  end

  defp create(ctx, fake, text, llm_extra \\ [], tools \\ nil) do
    llm =
      PyJSON.object(
        [model: "openai/fake-model", base_url: fake.url <> "/v1", api_key: "sk-fake"] ++ llm_extra
      )

    settings =
      if tools,
        do: PyJSON.object(llm: llm, tools: Enum.map(tools, &PyJSON.object(name: &1))),
        else: PyJSON.object(llm: llm)

    body =
      PyJSON.object(
        conversation_id: @id,
        workspace: PyJSON.object(working_dir: Path.join(ctx.root, "ws")),
        agent_settings: settings,
        autotitle: false,
        initial_message:
          PyJSON.object(role: "user", content: [PyJSON.object(type: "text", text: text)])
      )

    assert {201, _} = post("/api/conversations", body)
  end

  defp post(path, body) do
    conn =
      if body,
        do:
          conn(:post, path, PyJSON.encode!(body))
          |> Plug.Conn.put_req_header("content-type", "application/json"),
        else: conn(:post, path)

    conn = conn |> Plug.Conn.put_req_header("x-session-api-key", @key) |> ActorBox.Router.call([])
    {:ok, answer} = PyJSON.decode(conn.resp_body)
    {conn.status, answer}
  end

  defp get(path) do
    conn =
      conn(:get, path)
      |> Plug.Conn.put_req_header("x-session-api-key", @key)
      |> ActorBox.Router.call([])

    {:ok, answer} = PyJSON.decode(conn.resp_body)
    {conn.status, answer}
  end

  defp wait_for(fun, n \\ 200) do
    cond do
      fun.() -> :ok
      n == 0 -> flunk("timed out")
      true -> Process.sleep(50) && wait_for(fun, n - 1)
    end
  end

  defp wait(ctx, n \\ 400) do
    cond do
      not Run.running?(ctx.conv_dir) and status(ctx) != "running" -> :ok
      n == 0 -> flunk("the run did not end")
      true -> Process.sleep(50) && wait(ctx, n - 1)
    end
  end

  defp status(ctx) do
    {:ok, state} = PyJSON.decode(File.read!(Path.join(ctx.conv_dir, "base_state.json")))
    Object.get(state, "execution_status")
  end

  defp kinds(ctx, kind),
    do: ctx.conv_dir |> EventLog.read() |> Enum.filter(&(Object.get(&1, "kind") == kind))
end
