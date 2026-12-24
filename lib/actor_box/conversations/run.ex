defmodule ActorBox.Conversations.Run do
  @moduledoc """
  Running the agent: `LocalConversation.send_message`, `arun`, `pause` and
  `interrupt`, and the `EventService` around them, for an agent whose
  every step is one LLM call answered with text.

  - Sending a message (`deliver/5`): the agent is made ready first, once
    (`Agent.init_state`: the `SystemPromptEvent` with the system prompt,
    the tools and the dynamic context, as `ActorBox.Agent.Prompt` and
    `ActorBox.Agent.Tools` build them); a `finished` or `stuck`
    conversation becomes `idle`; then the user's `MessageEvent` and
    `last_user_message_id`.
  - A run (`start/2`) is a process of its own (one per conversation, under
    `ActorBox.Conversations.RunSupervisor`): `idle`, `paused`, `error` or
    `stuck` becomes `running`; then steps until the status is `paused`,
    `stuck` or `finished`. A step calls the model (`ActorBox.LLM.Client`)
    with the state lock released; each attempt the model answers (an
    empty answer retried included) logs a stats update
    (`ActorBox.LLM.Metrics`) as it is answered, before any retry wait;
    then the agent's `MessageEvent` and `finished`. An answer with no text
    (reasoning or thinking blocks only, or cut off by the token cap) is
    logged with the corrective nudge (an `environment`
    `MessageEvent`) and the run goes on to the next step. A message that
    arrived during the step runs another one. The run ends with a
    `full_state` update to the sockets (not logged). A run asked
    for while one is going (a message sent with `run`) starts once it ends,
    if the conversation is then `idle`.
  - Pause (`pause/3`): `idle` or `running` becomes `paused` with a
    `PauseEvent`, at once; a step in flight still finishes, its retries
    included (and leaves the conversation `finished`, as Python's does).
  - Interrupt (`interrupt/3`): the run is stopped where it waits for the
    model or for a retry, the conversation `paused` with an
    `InterruptEvent`; without a run it is a pause.
  - Errors end the run `error` with a `ConversationErrorEvent` (the SDK
    exception's class name and message; an authentication failure says
    the key is invalid); so do the iteration limit (`MaxIterationsReached`)
    and, until tools are ported, a reply that calls a tool.

  The state lock (`locked/2`) is Python's `with state:`: every change to a
  conversation's state and log, here and in `ActorBox.Conversations.Lifecycle`,
  holds it; the model is called without it, so a pause, an interrupt or a
  new message lands mid-call. An interrupt takes the lock before stopping
  the run, so the run is never stopped halfway through a write.

  A running conversation holds its lease (`ActorBox.Conversations.Lease.hold/1`)
  until the run ends, renewed every third of the lease's TTL.
  """

  use GenServer

  require Logger

  alias ActorBox.Agent.{Prompt, Tools}
  alias ActorBox.Conversations.{EventLog, Events, Lease, Lifecycle, Loaded, Store, Subscribers}
  alias ActorBox.LLM.{Call, Client, Error, Features, Metrics}
  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model

  @table __MODULE__
  @supervisor ActorBox.Conversations.RunSupervisor

  @doc false
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set])
    {:ok, nil}
  end

  ## The state lock

  @doc """
  Run `fun` holding `conv_dir`'s state lock (re-entrant in one process).
  """
  def locked(conv_dir, fun) do
    key = {__MODULE__, Path.expand(conv_dir)}

    if Process.get({:state_lock, key}) do
      fun.()
    else
      :global.trans(
        {key, self()},
        fn ->
          Process.put({:state_lock, key}, true)

          try do
            fun.()
          after
            Process.delete({:state_lock, key})
          end
        end,
        [node()],
        :infinity
      )
    end
  end

  @doc "Whether a run of `conv_dir` is going."
  def running?(conv_dir), do: runner(conv_dir) != nil

  defp runner(conv_dir) do
    case :ets.lookup(@table, Path.expand(conv_dir)) do
      [{_, pid, _rerun}] -> if Process.alive?(pid), do: pid
      _ -> nil
    end
  end

  defp set_rerun(conv_dir, value) do
    case :ets.lookup(@table, Path.expand(conv_dir)) do
      [{key, pid, _}] -> :ets.insert(@table, {key, pid, value})
      _ -> :ok
    end
  end

  ## Getting ready

  @doc """
  What a step needs of the agent: its tools, the system prompt and the
  model's features; `{:error, answer}` (501) for what is not ported yet.
  `launched` says whether the conversation was started in this process
  (its `current_datetime` is then a datetime, cut to the minute).
  """
  def prepare(%Model{} = state, launched) do
    agent = Model.dump(Model.get(state, "agent"), :plaintext)
    working_dir = state |> Model.get("workspace") |> Model.get("working_dir")

    registry =
      case Model.get(state, "secret_registry") do
        nil -> []
        registry -> registry |> Model.dump(:plaintext) |> Prompt.registry_secret_infos()
      end

    context = Object.get(agent, "agent_context")

    datetime =
      if match?(%Object{}, context),
        do: Prompt.formatted_datetime(Object.get(context, "current_datetime"), launched)

    with :ok <- agent_kind(agent),
         {:ok, tools} <- Tools.resolve(agent, working_dir),
         {:ok, {static, dynamic}} <-
           Prompt.build(agent, tools, registry,
             datetime_text: datetime,
             default_datetime_text: Prompt.now_minute()
           ),
         :ok <- known_model(Object.get(agent, "llm")) do
      {:ok, %{agent: agent, tools: tools, static: static, dynamic: dynamic}}
    else
      {:error, reason} -> {:error, {:json, 501, PyJSON.object(detail: reason)}}
    end
  end

  defp agent_kind(agent) do
    if Object.get(agent, "kind") in [nil, "Agent"],
      do: :ok,
      else: {:error, "Not implemented in actor-box yet: running a #{Object.get(agent, "kind")}"}
  end

  defp known_model(llm) do
    if Features.for_llm(llm),
      do: :ok,
      else:
        {:error,
         "Not implemented in actor-box yet: the model #{Object.get(llm, "model")} (no recorded features; set a base_url for an OpenAI-compatible endpoint)"}
  end

  ## Sending a message

  @doc """
  Check a message (a `Message` or `SendMessageRequest` dump) for what is
  ported: `{:ok, message}` (a plaintext `Message` dump) or `{:error, answer}`.
  """
  def message(%Object{} = request) do
    content = Object.get(request, "content") || []

    cond do
      Object.get(request, "sender_conversation_id") != nil ->
        {:error,
         {:json, 501,
          PyJSON.object(
            detail: "Not implemented in actor-box yet: messages sent by another conversation"
          )}}

      Enum.any?(content, &(Object.get(&1, "type") != "text")) ->
        {:error,
         {:json, 501,
          PyJSON.object(detail: "Not implemented in actor-box yet: image content in a message")}}

      true ->
        input = PyJSON.object(role: Object.get(request, "role") || "user", content: content)
        {:ok, model} = Model.validate("Message", input)
        {:ok, Model.dump(model, :plaintext, exclude_none: true)}
    end
  end

  @doc """
  `LocalConversation.send_message` on a woken conversation (`entry`):
  `{:ok, entry}` or `{:error, answer}` when the agent cannot be made ready.
  """
  def deliver(dir, hex, cipher, entry, %Object{} = message) do
    conv_dir = Path.join(dir, hex)

    locked(conv_dir, fn ->
      with {:ok, entry} <- ensure_agent_ready(conv_dir, entry, cipher) do
        entry =
          if status(entry) in ["finished", "stuck"],
            do: Lifecycle.set_field(conv_dir, entry, "execution_status", "idle", cipher),
            else: entry

        event =
          PyJSON.object(
            id: EventLog.uuid4(),
            timestamp: EventLog.timestamp(),
            source: "user",
            llm_message: message,
            activated_skills: [],
            extended_content: [],
            kind: "MessageEvent"
          )

        {entry, written} = append(conv_dir, entry, event, cipher)

        entry =
          Lifecycle.set_field(
            conv_dir,
            entry,
            "last_user_message_id",
            Object.get(written, "id"),
            cipher
          )

        {:ok, Loaded.put(dir, hex, entry)}
      end
    end)
  end

  # LocalConversation._ensure_agent_ready: the agent's LLMs registered
  # (their metrics in the stats), then Agent.init_state: the
  # SystemPromptEvent, unless the log has one.
  defp ensure_agent_ready(conv_dir, entry, cipher) do
    entry = register_llms(conv_dir, entry, cipher)

    if Enum.any?(EventLog.read(conv_dir), &(Object.get(&1, "kind") == "SystemPromptEvent")) do
      {:ok, entry}
    else
      with {:ok, ready} <- prepare(entry.state, Map.get(entry, :launched, false)) do
        dynamic = if ready.dynamic, do: [dynamic_context: text(ready.dynamic)], else: []

        event =
          PyJSON.object(
            [
              id: EventLog.uuid4(),
              timestamp: EventLog.timestamp(),
              source: "agent",
              system_prompt: text(ready.static),
              tools: Enum.map(ready.tools, & &1.event)
            ] ++ dynamic ++ [kind: "SystemPromptEvent"]
          )

        {entry, _} = append(conv_dir, entry, event, cipher)
        {:ok, entry}
      end
    end
  end

  # ConversationStats.register_llm for each LLM of the agent
  # (`get_all_llms`, in field order): new usage ids start at zero.
  defp register_llms(conv_dir, entry, cipher) do
    stats = entry.state |> Model.get("stats") |> Model.dump(:plaintext)
    usage = Object.get(stats, "usage_to_metrics") || %Object{}

    added =
      entry.state
      |> Model.get("agent")
      |> Model.dump(:plaintext)
      |> llms([])
      |> Enum.reverse()
      |> Enum.reduce(usage, fn llm, acc ->
        id = Object.get(llm, "usage_id") || "default"

        if Object.has_key?(acc, id),
          do: acc,
          else: Object.put(acc, id, Metrics.zero(Object.get(llm, "model")))
      end)

    if added == usage do
      entry
    else
      {:ok, model} =
        Model.validate("ConversationStats", Object.put(stats, "usage_to_metrics", added))

      save(conv_dir, %{entry | state: Model.put(entry.state, "stats", model)}, cipher)
    end
  end

  defp llms(%Object{pairs: pairs} = object, acc) do
    acc = if llm?(object), do: [object | acc], else: acc
    Enum.reduce(pairs, acc, fn {_k, v}, acc -> llms(v, acc) end)
  end

  defp llms(list, acc) when is_list(list), do: Enum.reduce(list, acc, &llms/2)
  defp llms(_, acc), do: acc

  defp llm?(object),
    do:
      Object.has_key?(object, "model") and Object.has_key?(object, "usage_id") and
        Object.has_key?(object, "num_retries")

  defp text(value), do: PyJSON.object(cache_prompt: false, type: "text", text: value)

  # ConversationState.append_event: the parent stamped, then HEAD moves to
  # the event unless it is a state update.
  defp append(conv_dir, entry, event, cipher) do
    state = entry.state

    written =
      EventLog.append(
        conv_dir,
        event,
        Model.get(state, "leaf_event_id"),
        Model.get(state, "head_is_empty")
      )

    if Object.get(written, "kind") == "ConversationStateUpdateEvent" do
      {entry, written}
    else
      state =
        state
        |> Model.put("leaf_event_id", Object.get(written, "id"))
        |> Model.put("head_is_empty", false)

      {save(conv_dir, %{entry | state: state}, cipher), written}
    end
  end

  defp save(conv_dir, entry, cipher) do
    Lifecycle.write_state(conv_dir, entry.state, cipher)
    %{entry | signature: Lifecycle.signature(conv_dir)}
  end

  defp status(entry), do: Model.get(entry.state, "execution_status")

  ## Starting a run

  @doc """
  `EventService.run`: start a run of a woken conversation. `:ok`, or
  `:already_running` (a run is going, or the status says `running`).
  """
  def start(dir, hex) do
    conv_dir = Path.join(dir, hex)

    locked(conv_dir, fn ->
      entry = Loaded.get(dir, hex)

      cond do
        running?(conv_dir) -> :already_running
        entry != nil and status(entry) == "running" -> :already_running
        true -> spawn_runner(dir, hex)
      end
    end)
  end

  @doc """
  A message sent with `run`: start a run, or have the one going start
  another when it ends.
  """
  def request(dir, hex) do
    conv_dir = Path.join(dir, hex)

    locked(conv_dir, fn ->
      case start(dir, hex) do
        :ok ->
          :ok

        :already_running ->
          set_rerun(conv_dir, true)
          :ok
      end
    end)
  end

  defp spawn_runner(dir, hex) do
    conv_dir = Path.join(dir, hex)

    {:ok, pid} =
      Task.Supervisor.start_child(@supervisor, fn -> run(dir, hex) end, restart: :temporary)

    # The runner waits for the lock this process holds, so it is listed
    # before it does anything.
    :ets.insert(@table, {Path.expand(conv_dir), pid, false})
    :ok
  end

  ## The run

  defp run(dir, hex) do
    conv_dir = Path.join(dir, hex)

    started =
      section(hex, fn dir, cipher, entry ->
        case Lease.hold(conv_dir) do
          :ok ->
            # arun: the agent made ready, then _start_running.
            {:ok, entry} =
              case ensure_agent_ready(conv_dir, entry, cipher) do
                {:ok, entry} -> {:ok, entry}
                {:error, _} -> {:ok, entry}
              end

            entry =
              if status(entry) in ["idle", "paused", "error", "stuck"],
                do: Lifecycle.set_field(conv_dir, entry, "execution_status", "running", cipher),
                else: entry

            Loaded.put(dir, hex, entry)
            :started

          :held ->
            :held
        end
      end)

    if started == :started do
      renewer = spawn_link(fn -> renew(conv_dir) end)
      loop(hex, 0)
      Process.unlink(renewer)
      Process.exit(renewer, :kill)
    end

    finish(dir, hex, started == :started)
  end

  # A section of the run: the conversation woken (under its lease and state
  # lock); nil when it is gone (deleted, archived, or another server's).
  defp section(hex, fun) do
    case Lifecycle.with_woken(hex, fun, :gone) do
      {:json, _, _} -> :gone
      {:unhandled, _} -> :gone
      other -> other
    end
  end

  defp renew(conv_dir) do
    Process.sleep(max(round(Lease.ttl() * 1000 / 3), 1000))

    case Lease.renew(conv_dir) do
      :ok -> renew(conv_dir)
      :lost -> Logger.error("Lost the lease of #{conv_dir} during a run")
    end
  end

  defp loop(hex, iteration) do
    prepared =
      section(hex, fn dir, cipher, entry ->
        conv_dir = Path.join(dir, hex)

        if status(entry) in ["paused", "stuck", "finished", "error"] do
          :stop
        else
          case prepare(entry.state, Map.get(entry, :launched, false)) do
            {:ok, ready} ->
              {:step, call(conv_dir, entry, ready),
               Model.get(entry.state, "last_user_message_id")}

            {:error, {:json, _, body}} ->
              fail(dir, hex, cipher, entry, "NotImplementedError", Object.get(body, "detail"))
              :stop
          end
        end
      end)

    case prepared do
      {:step, call, last_user_message_id} ->
        # Telemetry.on_response's stats callback: each answered attempt is
        # recorded when it is answered, before a retry's wait, so a pause
        # or an interrupt during the wait finds it.
        on_answer = fn response, info ->
          section(hex, fn dir, cipher, entry ->
            entry = record_stats(Path.join(dir, hex), entry, call, response, info, cipher)
            Loaded.put(dir, hex, entry)
            :ok
          end)
        end

        result = Client.generate(call, on_answer: on_answer)

        outcome =
          section(hex, fn dir, cipher, entry ->
            after_step(dir, hex, cipher, entry, result, last_user_message_id, iteration + 1)
          end)

        if outcome == :continue, do: loop(hex, iteration + 1)

      _ ->
        :ok
    end
  end

  defp call(conv_dir, entry, ready) do
    state = entry.state
    events = EventLog.read(conv_dir)

    leaf =
      EventLog.active_leaf(
        events,
        Model.get(state, "leaf_event_id"),
        Model.get(state, "head_is_empty")
      )

    messages = events |> EventLog.active_branch(leaf) |> Enum.flat_map(&to_messages/1)
    id = Model.get(state, "id") |> to_string()

    %Call{
      llm: Object.get(ready.agent, "llm"),
      messages: messages,
      tools: ready.tools,
      context: %{session_id: id, prompt_cache_key: id}
    }
  end

  # LLMConvertibleEvent.events_to_messages for the events of a text-only
  # conversation.
  defp to_messages(event) do
    case Object.get(event, "kind") do
      "SystemPromptEvent" ->
        parts =
          [Object.get(event, "system_prompt"), Object.get(event, "dynamic_context")]
          |> Enum.reject(&is_nil/1)
          |> Enum.map(&part/1)

        [%{role: "system", content: parts}]

      "MessageEvent" ->
        message = Object.get(event, "llm_message")
        extended = Object.get(event, "extended_content") || []
        parts = Enum.map((Object.get(message, "content") || []) ++ extended, &part/1)

        [
          %{
            role: Object.get(message, "role"),
            content: parts,
            reasoning_content: Object.get(message, "reasoning_content"),
            thinking_blocks: Object.get(message, "thinking_blocks") || []
          }
        ]

      _ ->
        []
    end
  end

  defp part(content),
    do: %{type: "text", text: Object.get(content, "text"), cache_prompt: false}

  # The rest of Agent.astep and the run loop, with the lock held again.
  defp after_step(dir, hex, cipher, entry, result, last_user_message_id, iteration) do
    conv_dir = Path.join(dir, hex)

    case result do
      {:ok, response, info, _metered} ->
        # Every answered attempt was metered as it was answered (on_answer).
        cond do
          response.tool_calls != [] ->
            names =
              Enum.map_join(response.tool_calls, ", ", fn tool_call ->
                tool_call |> Object.get("function") |> then(&(&1 && Object.get(&1, "name")))
              end)

            fail(
              dir,
              hex,
              cipher,
              entry,
              "NotImplementedError",
              "Not implemented in actor-box yet: executing tool calls (the model called #{names})"
            )

            :stop

          is_binary(response.content) and String.trim(response.content) != "" ->
            # LLMResponseType.CONTENT: the reply, then finished.
            {entry, _} = append(conv_dir, entry, agent_message(response, info), cipher)
            entry = Lifecycle.set_field(conv_dir, entry, "execution_status", "finished", cipher)
            entry = Loaded.put(dir, hex, entry)
            next(dir, hex, cipher, entry, last_user_message_id, iteration)

          true ->
            # REASONING_ONLY or EMPTY (an answer cut off by the token cap):
            # the message, then the corrective nudge; the run goes on.
            {entry, _} = append(conv_dir, entry, agent_message(response, info), cipher)
            {entry, _} = append(conv_dir, entry, nudge(), cipher)
            entry = Loaded.put(dir, hex, entry)
            next(dir, hex, cipher, entry, last_user_message_id, iteration)
        end

      {:error, %Error{} = error} ->
        # Answers before the failure (empty replies) were metered as they
        # came (on_answer), whatever the failure.
        case error do
          %Error{kind: :auth} ->
            fail(
              dir,
              hex,
              cipher,
              entry,
              "LLMAuthenticationError",
              "Your LLM API key appears to be invalid or has expired."
            )

          _ ->
            fail(dir, hex, cipher, entry, Error.code(error), error.message)
        end

        :stop
    end
  end

  # The agent's MessageEvent for an answer (Message.from_llm_chat_message:
  # text content, even blank, is one part; reasoning_content and the
  # thinking blocks kept, dumped without None as event files are).
  defp agent_message(response, info) do
    content =
      if is_binary(response.content),
        do: [PyJSON.object(cache_prompt: false, type: "text", text: response.content)],
        else: []

    reasoning =
      if response.reasoning_content != nil,
        do: [reasoning_content: response.reasoning_content],
        else: []

    message =
      PyJSON.object(
        [role: "assistant", content: content, attempt_id: info.attempt_id] ++
          reasoning ++ [thinking_blocks: Enum.map(response.thinking_blocks, &drop_nil/1)]
      )

    PyJSON.object(
      [
        id: EventLog.uuid4(),
        timestamp: EventLog.timestamp(),
        source: "agent",
        llm_message: message
      ] ++
        if(response.id, do: [llm_response_id: response.id], else: []) ++
        [activated_skills: [], extended_content: [], kind: "MessageEvent"]
    )
  end

  defp drop_nil(%Object{pairs: pairs}),
    do: %Object{pairs: Enum.reject(pairs, fn {_k, v} -> is_nil(v) end)}

  @nudge "Your last response did not include a function call or a message. Please use a tool to proceed with the task."

  # ResponseDispatchMixin._send_corrective_nudge.
  defp nudge do
    PyJSON.object(
      id: EventLog.uuid4(),
      timestamp: EventLog.timestamp(),
      source: "environment",
      llm_message:
        PyJSON.object(
          role: "user",
          content: [PyJSON.object(cache_prompt: false, type: "text", text: @nudge)],
          thinking_blocks: []
        ),
      activated_skills: [],
      extended_content: [],
      kind: "MessageEvent"
    )
  end

  # After a step: a message that arrived meanwhile runs another; the
  # iteration limit ends the run.
  defp next(dir, hex, cipher, entry, last_user_message_id, iteration) do
    conv_dir = Path.join(dir, hex)
    finished = status(entry) == "finished"
    arrived = Model.get(entry.state, "last_user_message_id") != last_user_message_id
    limit = Model.get(entry.state, "max_iterations") || 500

    cond do
      arrived and finished and iteration >= limit ->
        entry = Lifecycle.set_field(conv_dir, entry, "execution_status", "idle", cipher)
        Loaded.put(dir, hex, entry)
        :stop

      arrived and finished ->
        entry = Lifecycle.set_field(conv_dir, entry, "execution_status", "running", cipher)
        Loaded.put(dir, hex, entry)
        :continue

      iteration >= limit and finished ->
        :stop

      iteration >= limit ->
        fail(
          dir,
          hex,
          cipher,
          entry,
          "MaxIterationsReached",
          "Agent reached maximum iterations limit (#{limit})."
        )

        :stop

      true ->
        :continue
    end
  end

  # Telemetry.on_response, then the stats callback's update event (only
  # the totals of each usage, as ConversationStats serializes for events).
  defp record_stats(conv_dir, entry, call, response, info, cipher) do
    features = Features.for_llm(call.llm)

    stats =
      entry.state
      |> Model.get("stats")
      |> Model.dump(:plaintext)
      |> Metrics.record(
        call.llm,
        response,
        Map.put(info, :max_input_tokens, Features.get(features, "max_input_tokens"))
      )

    {:ok, model} = Model.validate("ConversationStats", stats)
    entry = save(conv_dir, %{entry | state: Model.put(entry.state, "stats", model)}, cipher)

    value =
      PyJSON.object(stats: Model.dump(model, :redact))
      |> Store.snapshot_stats()
      |> Object.get("stats")

    {entry, _} = append(conv_dir, entry, EventLog.state_update("stats", value), cipher)
    entry
  end

  # arun's error handling: ERROR, then a ConversationErrorEvent.
  # ConversationErrorEvent.classify, as written when the event is made.
  defp classification(code, detail) do
    {kind, retryable, action} = ActorBox.Conversations.ErrorClassification.classify(code, detail)
    PyJSON.object(kind: kind, retryable: retryable, user_action: action)
  end

  defp fail(dir, hex, cipher, entry, code, detail) do
    conv_dir = Path.join(dir, hex)
    Logger.error("Error during conversation run: #{code}: #{detail}")
    entry = Lifecycle.set_field(conv_dir, entry, "execution_status", "error", cipher)

    event =
      PyJSON.object(
        id: EventLog.uuid4(),
        timestamp: EventLog.timestamp(),
        source: "environment",
        code: code,
        detail: detail,
        classification: classification(code, detail),
        kind: "ConversationErrorEvent"
      )

    {entry, _} = append(conv_dir, entry, event, cipher)
    Loaded.put(dir, hex, entry)
  end

  # _run_and_publish's end: the run is over, the state published, and a
  # run asked for meanwhile started if the conversation is idle.
  defp finish(dir, hex, held) do
    conv_dir = Path.join(dir, hex)

    locked(conv_dir, fn ->
      rerun =
        case :ets.lookup(@table, Path.expand(conv_dir)) do
          [{_, pid, rerun}] when pid == self() -> rerun
          _ -> false
        end

      :ets.delete(@table, Path.expand(conv_dir))
      if held, do: Lease.unhold(conv_dir)
      entry = Loaded.get(dir, hex)
      if entry, do: Subscribers.publish(conv_dir, nil, Events.full_state(entry.state))
      if rerun and entry != nil and status(entry) == "idle", do: start(dir, hex)
    end)

    :ok
  end

  ## Pause and interrupt

  @doc "`EventService.pause` on a woken conversation."
  def pause(dir, hex, cipher) do
    conv_dir = Path.join(dir, hex)

    locked(conv_dir, fn ->
      set_rerun(conv_dir, false)
      entry = Loaded.get(dir, hex)
      if entry, do: pause_entry(dir, hex, cipher, entry)
      publish_state(dir, hex)
    end)

    :ok
  end

  @doc """
  `LocalConversation.pause` on a loaded entry: `idle` or `running` becomes
  `paused`, then a `PauseEvent`. Returns the entry.
  """
  def pause_entry(dir, hex, cipher, entry) do
    conv_dir = Path.join(dir, hex)

    if status(entry) in ["idle", "running"] do
      entry = Lifecycle.set_field(conv_dir, entry, "execution_status", "paused", cipher)
      {entry, _} = append(conv_dir, entry, EventLog.pause_event(), cipher)
      Loaded.put(dir, hex, entry)
    else
      entry
    end
  end

  @doc "`EventService.interrupt` on a woken conversation."
  def interrupt(dir, hex, cipher) do
    conv_dir = Path.join(dir, hex)

    locked(conv_dir, fn ->
      set_rerun(conv_dir, false)

      case runner(conv_dir) do
        nil ->
          entry = Loaded.get(dir, hex)
          if entry, do: pause_entry(dir, hex, cipher, entry)

        pid ->
          stop_runner(pid)
          entry = Loaded.get(dir, hex)

          if entry do
            entry = Lifecycle.set_field(conv_dir, entry, "execution_status", "paused", cipher)

            event =
              PyJSON.object(
                id: EventLog.uuid4(),
                timestamp: EventLog.timestamp(),
                source: "user",
                kind: "InterruptEvent"
              )

            {entry, _} = append(conv_dir, entry, event, cipher)
            Loaded.put(dir, hex, entry)
          end

          :ets.delete(@table, Path.expand(conv_dir))
          Lease.unhold(conv_dir)
          publish_state(dir, hex)
      end

      publish_state(dir, hex)
    end)

    :ok
  end

  @doc """
  Stop a run without a trace (the conversation is archived or deleted).
  Call it holding the state lock.
  """
  def stop(conv_dir) do
    case runner(conv_dir) do
      nil ->
        :ok

      pid ->
        stop_runner(pid)
        :ets.delete(@table, Path.expand(conv_dir))
        Lease.unhold(conv_dir)
    end
  end

  defp stop_runner(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    end
  end

  defp publish_state(dir, hex) do
    case Loaded.get(dir, hex) do
      nil -> :ok
      entry -> Subscribers.publish(Path.join(dir, hex), nil, Events.full_state(entry.state))
    end
  end
end
