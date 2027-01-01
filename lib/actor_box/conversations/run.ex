defmodule ActorBox.Conversations.Run do
  @moduledoc """
  Running the agent: `LocalConversation.send_message`, `arun`, `pause` and
  `interrupt`, and the `EventService` around them: each step is one LLM
  call, answered with text or with tool calls.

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
    `MessageEvent`) and the run goes on to the next step. An answer with
    tool calls (`ActorBox.Agent.ToolCalls`) logs each call's
    `ActionEvent` (a refused call's `AgentErrorEvent` after it), then its
    stats update, then runs the calls in order up to a `finish` and logs
    their results; `finish` ends the run `finished`. Calls left without a
    result (after a `finish`) run at the next step, before the model is
    called. A message that
    arrived during the step runs another one. The run ends with a
    `full_state` update to the sockets (not logged). A run asked
    for while one is going (a message sent with `run`) starts once it ends,
    if the conversation is then `idle`.
  - Pause (`pause/3`): `idle` or `running` becomes `paused` with a
    `PauseEvent`, at once; a step in flight still finishes, its retries
    included (and leaves the conversation `finished`, as Python's does).
    While a step's tool calls run (holding the state lock), the pause is
    parked (`park_pause_or_lock/2`) and applied when the batch ends.
  - Interrupt (`interrupt/3`): the run is stopped where it waits for the
    model or for a retry, the conversation `paused` with an
    `InterruptEvent`; without a run it is a pause.
  - Errors end the run `error` with a `ConversationErrorEvent` (the SDK
    exception's class name and message; an authentication failure says
    the key is invalid); so do the iteration limit (`MaxIterationsReached`)
    and a reply that calls a tool actor-box does not run.

  The state lock (`locked/2`) is Python's `with state:`: every change to a
  conversation's state and log, here and in `ActorBox.Conversations.Lifecycle`,
  holds it; the model is called without it, so a pause, an interrupt or a
  new message lands mid-call. Tools run with it held, as in Python; the
  event history is read without it (`ActorBox.Conversations.Events`). An interrupt takes the lock before stopping
  the run, so the run is never stopped halfway through a write.

  A running conversation holds its lease (`ActorBox.Conversations.Lease.hold/1`)
  until the run ends, renewed every third of the lease's TTL.
  """

  use GenServer

  require Logger

  alias ActorBox.LLM.Router
  alias ActorBox.MCP
  alias ActorBox.Agent.{Condenser, Confirmation, Prompt, StuckDetector, ToolCalls, Tools}

  alias ActorBox.Conversations.{
    AskUser,
    AutoTitle,
    EventLog,
    Events,
    Hooks,
    Lease,
    Lifecycle,
    Loaded,
    RunSlots,
    StateLock,
    Store,
    Reactions,
    Subscribers
  }

  alias ActorBox.LLM.{Call, Client, Error, Features, Metrics}
  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Skills.{Catalog, Frontmatter, Skill}
  alias ActorBox.Skills.Loader, as: SkillLoader
  alias ActorBox.Skills.Paths, as: SkillPaths
  alias ActorBox.Secrets.Registry, as: SecretRegistry
  alias ActorBox.Settings.Model

  @table __MODULE__
  @supervisor ActorBox.Conversations.RunSupervisor

  @doc false
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set])
    ActorBox.Tools.FileEditor.create_table()
    {:ok, %{steps: %{}, pauses: MapSet.new(), inbox: %{}}}
  end

  # The step marks and the parked pauses (Python's `_step_holds_state_lock`
  # and `_pause_pending`, changed under its `_inbox_lock`): one call each,
  # so a pause is parked only while the step that will apply it holds the
  # lock.
  @impl true
  # A new step starts with no pause parked (one left by a run that was
  # killed is dropped).
  def handle_call({:step, key, pid}, _from, state),
    do:
      {:reply, :ok,
       %{state | steps: Map.put(state.steps, key, pid), pauses: MapSet.delete(state.pauses, key)}}

  # The step's end: whether a pause was parked, and the messages parked
  # meanwhile (Python's `_inbox`), in arrival order.
  def handle_call({:step_end, key}, _from, state) do
    {inbox, rest} = Map.pop(state.inbox, key, [])

    {:reply, {MapSet.member?(state.pauses, key), Enum.reverse(inbox)},
     %{
       state
       | steps: Map.delete(state.steps, key),
         pauses: MapSet.delete(state.pauses, key),
         inbox: rest
     }}
  end

  def handle_call({:park_message, key, item}, _from, state) do
    case state.steps do
      %{^key => pid} ->
        if Process.alive?(pid),
          do:
            {:reply, :parked,
             %{state | inbox: Map.update(state.inbox, key, [item], &[item | &1])}},
          else: {:reply, :not_held, state}

      _ ->
        {:reply, :not_held, state}
    end
  end

  def handle_call({:park_pause, key}, _from, state) do
    case state.steps do
      %{^key => pid} ->
        if Process.alive?(pid),
          do: {:reply, :parked, %{state | pauses: MapSet.put(state.pauses, key)}},
          else: {:reply, :not_held, state}

      _ ->
        {:reply, :not_held, state}
    end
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
      :ok = StateLock.acquire(key)
      held(key, fun)
    end
  end

  @doc """
  `fun` under `conv_dir`'s state lock if it is free now: `{:ok, result}`,
  or `:busy`.
  """
  def try_locked(conv_dir, fun) do
    key = {__MODULE__, Path.expand(conv_dir)}

    cond do
      Process.get({:state_lock, key}) -> {:ok, fun.()}
      StateLock.try_acquire(key) -> {:ok, held(key, fun)}
      true -> :busy
    end
  end

  defp held(key, fun) do
    Process.put({:state_lock, key}, true)

    try do
      fun.()
    after
      Process.delete({:state_lock, key})
      StateLock.release(key)
    end
  end

  @doc "Whether a run of `conv_dir` is going."
  def running?(conv_dir), do: runner(conv_dir) != nil

  @doc "The process of the run of `conv_dir` going, or nil."
  def runner_pid(conv_dir), do: runner(conv_dir)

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
  def prepare(%Model{} = state, launched, profiles \\ nil) do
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
         {:ok, tools} <-
           Tools.resolve(agent, working_dir,
             mcp: mcp_key(state),
             runtime_mcp: Model.get(state, "runtime_mcp_servers") || [],
             profiles: profiles
           ),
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

  # The conversation's MCP servers are keyed by its id (32 hex digits).
  defp mcp_key(state), do: state |> Model.get("id") |> to_string() |> String.replace("-", "")

  defp agent_kind(agent) do
    if Object.get(agent, "kind") in [nil, "Agent"],
      do: :ok,
      else: {:error, "Not implemented in actor-box yet: running a #{Object.get(agent, "kind")}"}
  end

  defp known_model(llm) do
    llm = if Router.router?(llm), do: elem(Router.select(llm), 1), else: llm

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
  `sender_line`, the line a message another conversation sent opens with
  (`ActorBox.Conversations.Sender`), goes first; such a request comes
  without its `sender_conversation_id`.
  """
  def message(%Object{} = request, sender_line \\ nil) do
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
        content =
          if sender_line,
            do: [PyJSON.object(type: "text", text: sender_line) | content],
            else: content

        input = PyJSON.object(role: Object.get(request, "role") || "user", content: content)
        {:ok, model} = Model.validate("Message", input)
        {:ok, Model.dump(model, :plaintext, exclude_none: true)}
    end
  end

  @doc """
  `LocalConversation.send_message` on a woken conversation (`entry`):
  `{:ok, entry}` or `{:error, answer}` when the agent cannot be made ready.
  `author` is the `MessageAuthor` the saved event shows (`Auth.author/1`).
  """
  def deliver(
        dir,
        hex,
        cipher,
        entry,
        %Object{} = message,
        message_id \\ nil,
        author \\ nil,
        sender \\ nil
      ) do
    conv_dir = Path.join(dir, hex)

    locked(conv_dir, fn ->
      with {:ok, entry} <- ensure_agent_ready(conv_dir, entry, cipher) do
        if message_id != nil and saved?(conv_dir, message_id),
          # sent again under the same id
          do: {:ok, entry},
          else: append_user_message(dir, hex, cipher, entry, message, message_id, author, sender)
      end
    end)
  end

  defp append_user_message(dir, hex, cipher, entry, message, message_id, author, sender) do
    conv_dir = Path.join(dir, hex)

    entry =
      if status(entry) in ["finished", "stuck"],
        do: Lifecycle.set_field(conv_dir, entry, "execution_status", "idle", cipher),
        else: entry

    {extended, activated} = user_message_suffix(entry.state, message)

    entry =
      if activated != [] do
        known = Model.get(entry.state, "activated_knowledge_skills") || []

        %{
          entry
          | state: Model.put(entry.state, "activated_knowledge_skills", known ++ activated)
        }
      else
        entry
      end

    event =
      PyJSON.object(
        id: message_id || EventLog.uuid4(),
        timestamp: EventLog.timestamp(),
        source: "user",
        llm_message: message,
        activated_skills: activated,
        extended_content: extended,
        sender: sender,
        author: author,
        kind: "MessageEvent"
      )

    # sender: left out when None, as every unset field of a saved event.
    event = if sender, do: event, else: Object.delete(event, "sender")

    # author: excluded when None (MessageEvent.author's exclude_if).
    event = if author, do: event, else: Object.delete(event, "author")

    {entry, event} = user_prompt_hooks(conv_dir, entry, event, message, cipher)
    {entry, written} = append(conv_dir, entry, event, cipher)

    entry =
      Lifecycle.set_field(
        conv_dir,
        entry,
        "last_user_message_id",
        Object.get(written, "id"),
        cipher
      )

    entry = Loaded.put(dir, hex, entry)
    AutoTitle.schedule(dir, hex, entry, message)
    {:ok, entry}
  end

  @doc "Whether the log has an event with this id (`id in state.events`)."
  def saved?(conv_dir, id), do: conv_dir |> EventLog.index() |> EventLog.index_of(id) != nil

  # The LLMConvertibleEvent kinds but the rejection of a step.
  @read_kinds ~w(SystemPromptEvent MessageEvent ActionEvent ObservationEvent AgentErrorEvent CondensationSummaryEvent ContextWarningEvent ReactionEvent)

  @doc """
  `EventService._is_unread_sync`: the conversation is idle and the saved
  message `id` is the latest event on the active branch the agent reads
  (an `LLMConvertibleEvent`), other than the rejection of a step.
  """
  def unread?(conv_dir, entry, id, approve_pending \\ true) do
    # Without approve_pending a waiting step counts too: the run is then
    # refused (409), and the sender must hear it.
    ready = if approve_pending, do: ["idle"], else: ["idle", "waiting_for_confirmation"]
    status(entry) in ready and latest_read_id(conv_dir, entry.state) == id
  end

  defp latest_read_id(conv_dir, state) do
    events = EventLog.read(conv_dir)

    leaf =
      EventLog.active_leaf(
        events,
        Model.get(state, "leaf_event_id"),
        Model.get(state, "head_is_empty")
      )

    latest =
      events
      |> EventLog.active_branch(leaf)
      |> Enum.reverse()
      |> Enum.find(&(Object.get(&1, "kind") in @read_kinds))

    latest && Object.get(latest, "id")
  end

  # LocalConversation._ensure_agent_ready: the agent's LLMs registered
  # (their metrics in the stats), then Agent.init_state: the
  # SystemPromptEvent, unless the log has one.
  defp ensure_agent_ready(conv_dir, entry, cipher) do
    with {:ok, entry} <- ensure_plugins_loaded(conv_dir, entry, cipher),
         {:ok, entry} <- ensure_system_prompt(conv_dir, entry, cipher) do
      {:ok, inject_session_context(conv_dir, entry, cipher)}
    end
  end

  # LocalConversation._ensure_plugins_loaded, once per process: project
  # skills resolved from the workspace (authoritative over same-named context
  # skills, the context's deny-list applied). Ambient plugins (installed,
  # user or project plugin directories) and marketplaces are not ported.
  defp ensure_plugins_loaded(conv_dir, entry, cipher) do
    if Map.get(entry, :plugins_loaded, false) do
      {:ok, entry}
    else
      working_dir = entry.state |> Model.get("workspace") |> Model.get("working_dir")
      agent = Model.get(entry.state, "agent")
      context = Model.get(agent, "agent_context")

      case ambient_plugins(working_dir) do
        [_ | _] = found ->
          {:error,
           {:json, 501,
            PyJSON.object(
              detail:
                "Not implemented in actor-box yet: loading the plugins #{Enum.join(found, ", ")}"
            )}}

        [] ->
          entry =
            if match?(%Model{}, context) and Model.get(context, "load_project_skills") == true do
              project =
                working_dir
                |> SkillLoader.load_available_skills(include_project: true)
                |> Enum.map(&elem(&1, 1))

              if project != [] do
                disabled = MapSet.new(Model.get(context, "disabled_skills") || [])

                skills =
                  project
                  |> Catalog.merge_skills_by_name(Model.get(context, "skills"))
                  |> Enum.reject(&MapSet.member?(disabled, Model.get(&1, "name")))

                agent = Model.put(agent, "agent_context", Model.put(context, "skills", skills))
                Lifecycle.set_field(conv_dir, entry, "agent", agent, cipher)
              else
                entry
              end
            else
              entry
            end

          entry = Map.put(entry, :plugins_loaded, true)
          {:ok, load_hooks(conv_dir, entry, cipher)}
      end
    end
  end

  # load_available_plugins(work_dir, include_user=True, include_project=True):
  # the ambient plugins' names.
  defp ambient_plugins(working_dir) do
    working_dir
    |> ActorBox.Plugins.Discovery.load_available(include_user: true, include_project: true)
    |> Enum.map(& &1.name)
  end

  defp ensure_system_prompt(conv_dir, entry, cipher) do
    entry = register_llms(conv_dir, entry, cipher)

    if Enum.any?(EventLog.read(conv_dir), &(Object.get(&1, "kind") == "SystemPromptEvent")) do
      {:ok, entry}
    else
      with {:ok, ready} <-
             prepare(
               entry.state,
               Map.get(entry, :launched, false),
               Map.get(entry, :tool_profiles)
             ) do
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
    # LLMs added to the registry before it was subscribed (a switch before
    # the agent was ready) are never registered with the stats.
    unmetered = Map.get(entry, :unmetered, MapSet.new())

    agent_llms =
      entry.state |> Model.get("agent") |> Model.dump(:plaintext) |> llms([]) |> Enum.reverse()

    registry =
      Enum.reduce(agent_llms, Map.get(entry, :llm_registry, %{}), fn llm, acc ->
        Map.put_new(acc, Object.get(llm, "usage_id") || "default", llm)
      end)

    # The agent's tools are made once per process: switch_llm's list of
    # saved profiles is the one read then.
    entry =
      entry
      |> Map.put(:llm_registry, registry)
      |> Map.put(:agent_ready, true)
      |> Map.put_new_lazy(:tool_profiles, &Tools.profile_names/0)

    added =
      Enum.reduce(agent_llms, usage, fn llm, acc ->
        id = Object.get(llm, "usage_id") || "default"

        if Object.has_key?(acc, id) or MapSet.member?(unmetered, id),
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

  # get_all_llms yields only plain LLMs: a router is walked, not yielded.
  defp llm?(object),
    do:
      Object.has_key?(object, "model") and Object.has_key?(object, "usage_id") and
        Object.has_key?(object, "num_retries") and not Router.router?(object)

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

      entry = save(conv_dir, %{entry | state: state}, cipher)

      # _flush_pending_reactions: the user's reactions held back while
      # calls waited join the log once every call is answered.
      entry =
        conv_dir
        |> Reactions.due(entry.state, written)
        |> Enum.reduce(entry, fn reaction, entry ->
          {entry, _} = append(conv_dir, entry, reaction, cipher)
          entry
        end)

      {entry, written}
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

  @doc "The 429 a full server gives a run (`ConversationRunLimitExceeded`)."
  def run_limit, do: "Conversation run limit reached. Retry the request later."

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

        :limit ->
          :limit
      end
    end)
  end

  # The first run of a chain takes a run slot (a create's, shared, or a new
  # one); a full server refuses it (`:limit`) before anything happens.
  defp spawn_runner(dir, hex) do
    conv_dir = Path.join(dir, hex)

    {:ok, pid} =
      Task.Supervisor.start_child(
        @supervisor,
        fn ->
          receive do
            :go -> run(dir, hex)
            :stop -> :ok
          end
        end,
        restart: :temporary
      )

    # A create's slot, or the finishing run's own (its successor takes it
    # over, as a chained run shares the session permit).
    admitted =
      case RunSlots.current() || RunSlots.held_by(self()) do
        nil -> match?({:ok, _}, RunSlots.acquire(pid))
        slot -> RunSlots.share(slot, pid) == :ok or match?({:ok, _}, RunSlots.acquire(pid))
      end

    if admitted do
      # The runner waits for the lock this process holds, so it is listed
      # before it does anything.
      :ets.insert(@table, {Path.expand(conv_dir), pid, false})
      send(pid, :go)
      :ok
    else
      send(pid, :stop)
      :limit
    end
  end

  ## The run

  defp run(dir, hex) do
    conv_dir = Path.join(dir, hex)

    started =
      section(hex, fn dir, cipher, entry ->
        case Lease.hold(conv_dir) do
          :ok ->
            # The run's own hold, given back once (`unhold_run/1`).
            :ets.insert(@table, {{:hold, Path.expand(conv_dir)}})
            # arun: the agent made ready, then _start_running.
            {:ok, entry} =
              case ensure_agent_ready(conv_dir, entry, cipher) do
                {:ok, entry} -> {:ok, entry}
                {:error, _} -> {:ok, entry}
              end

            # _resume_if_stuck: a stuck conversation's run starts a fresh
            # detection window.
            entry =
              if status(entry) == "stuck",
                do:
                  Map.put(
                    entry,
                    :stuck,
                    StuckDetector.mark_resumed(
                      Map.get(entry, :stuck, StuckDetector.new()),
                      conv_dir,
                      entry.state
                    )
                  ),
                else: entry

            # A run while a step waits for confirmation approves it
            # ("pending actions confirmed"): its actions run first.
            entry =
              if status(entry) in ["idle", "paused", "error", "stuck", "waiting_for_confirmation"],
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
      pulse = spawn_link(&pulse/0)
      loop(hex, 0)

      for pid <- [renewer, pulse] do
        Process.unlink(pid)
        Process.exit(pid, :kill)
      end
    end

    finish(dir, hex, started == :started)
  end

  # A section of the run: the conversation woken (under its lease and state
  # lock); nil when it is gone (deleted, archived, or another server's).
  # A section for a write that names its store (a title, a helper's or a
  # judge's answer, a goal update): only that store's conversation, so a
  # late answer never lands in another store's conversation of the same id.
  defp section(dir, hex, fun) do
    want = Path.expand(dir)

    section(hex, fn woken, cipher, entry ->
      if Path.expand(woken) == want, do: fun.(woken, cipher, entry), else: :gone
    end)
  end

  defp section(hex, fun) do
    case Lifecycle.with_woken(hex, fun, :gone) do
      {:json, _, _} -> :gone
      {:unhandled, _} -> :gone
      other -> other
    end
  end

  # Holds are counted (the conversation's activity holds the lease too):
  # a run gives back only the hold it took, even when it was stopped
  # before taking one.
  defp unhold_run(conv_dir) do
    if :ets.take(@table, {:hold, Path.expand(conv_dir)}) != [], do: Lease.unhold(conv_dir)
  end

  # `_token_streaming_callback`: a streamed chunk whose choices carry text
  # or reasoning (an empty string counts, None does not) is activity.
  defp text_delta?(data) do
    case ActorBox.PyJSON.decode(data) do
      {:ok, %ActorBox.PyJSON.Object{} = chunk} ->
        Enum.any?(List.wrap(ActorBox.PyJSON.Object.get(chunk, "choices")), fn choice ->
          delta =
            is_struct(choice, ActorBox.PyJSON.Object) &&
              ActorBox.PyJSON.Object.get(choice, "delta")

          is_struct(delta, ActorBox.PyJSON.Object) and
            (is_binary(ActorBox.PyJSON.Object.get(delta, "content")) or
               is_binary(ActorBox.PyJSON.Object.get(delta, "reasoning_content")))
        end)

      _ ->
        false
    end
  end

  # `_pulse_execution_activity`: a run in flight is activity for
  # `/server_info`'s idle clock, every ACTIVITY_SIGNAL_INTERVAL (30 s), even
  # while a tool or the model is silent.
  defp pulse do
    Process.sleep(30_000)
    ActorBox.IdleClock.mark()
    pulse()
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

        {entry, stuck} =
          if status(entry) in ["paused", "stuck", "finished", "error"],
            do: {entry, :ok},
            else: check_stuck(dir, hex, cipher, entry)

        pending =
          if status(entry) in ["paused", "stuck", "finished", "error"] or stuck == :stuck,
            do: [],
            else: pending(conv_dir, entry)

        cond do
          status(entry) == "finished" and stop_hooks?(conv_dir, entry) ->
            {:stop_hooks, Hooks.for_event(hook_config(entry), "stop", nil), hook_context(entry)}

          status(entry) in ["paused", "stuck", "finished", "error"] ->
            :stop

          stuck == :stuck ->
            :stop

          pending != [] ->
            # astep: actions left without a result (calls after a finish)
            # run first, as a step of their own.
            last = Model.get(entry.state, "last_user_message_id")
            entry = run_batch(dir, hex, cipher, entry, pending)
            {:pending, next(dir, hex, cipher, entry, last, iteration + 1)}

          blocked = blocked_message(entry) ->
            # The last user message was blocked by a UserPromptSubmit hook:
            # the step ends the turn without a call.
            Logger.info("User message blocked by hook: #{blocked}")
            entry = pop_blocked(conv_dir, entry, "blocked_messages", last_message(entry), cipher)
            last = last_message(entry)
            entry = Lifecycle.set_field(conv_dir, entry, "execution_status", "finished", cipher)
            entry = Loaded.put(dir, hex, entry)
            # The step counts toward max_iterations, as every step does.
            {:pending, next(dir, hex, cipher, entry, last, iteration + 1)}

          true ->
            case prepare(
                   entry.state,
                   Map.get(entry, :launched, false),
                   Map.get(entry, :tool_profiles)
                 ) do
              {:ok, ready} ->
                {entry, ready} = route(entry, ready)
                entry = Map.put(entry, :summary_tools, summary_tools(ready.tools))
                Loaded.put(dir, hex, entry)
                last = Model.get(entry.state, "last_user_message_id")

                case condensation_plan(conv_dir, entry, ready) do
                  nil -> {:step, call(conv_dir, entry, ready), last}
                  plan -> {:condense, plan, call(conv_dir, entry, ready), last}
                end

              {:error, {:json, _, body}} ->
                fail(dir, hex, cipher, entry, "NotImplementedError", Object.get(body, "detail"))
                :stop
            end
        end
      end)

    case prepared do
      {:pending, :continue} ->
        loop(hex, iteration + 1)

      {:stop_hooks, hooks, context} ->
        # Stop hooks run with the state lock released; a pause or a message
        # meanwhile is seen before their verdict is.
        results =
          Hooks.run_all(
            hooks,
            %{event_type: "Stop", metadata: PyJSON.object(reason: "agent_finished")},
            context,
            true
          )

        case section(hex, &after_stop_hooks(&1, hex, &2, &3, results)) do
          :continue -> loop(hex, iteration)
          _ -> :ok
        end

      {:condense, plan, call, last_user_message_id} ->
        # prepare_llm_messages: the condenser's Condensation ends the step;
        # a soft requirement it cannot meet goes on with the view as it is.
        case condense(hex, plan, last_user_message_id, iteration + 1) do
          :continue -> loop(hex, iteration + 1)
          :condensed -> :ok
          :uncondensed -> agent_call(hex, call, last_user_message_id, iteration)
          :stop -> :ok
        end

      {:step, call, last_user_message_id} ->
        agent_call(hex, call, last_user_message_id, iteration)

      _ ->
        :ok
    end
  end

  # _check_stuck_or_nudge, before each step of a conversation with
  # stuck_detection on: a repeating action-error streak nudges the model
  # once (an `environment` message, and the step goes on); a stuck pattern
  # sets `stuck` and ends the run.
  defp check_stuck(dir, hex, cipher, entry) do
    if Model.get(entry.state, "stuck_detection") == false do
      {entry, :ok}
    else
      conv_dir = Path.join(dir, hex)
      memory = Map.get(entry, :stuck, StuckDetector.new())
      summary_tools = Map.get(entry, :summary_tools, MapSet.new())

      case StuckDetector.check(memory, conv_dir, entry.state, &MapSet.member?(summary_tools, &1)) do
        {:nudge, text, memory} ->
          entry = Map.put(entry, :stuck, memory)
          {entry, _} = append(conv_dir, entry, environment_message(text), cipher)
          Loaded.put(dir, hex, entry)
          {entry, :ok}

        :stuck ->
          Logger.warning("Stuck pattern detected.")
          entry = Lifecycle.set_field(conv_dir, entry, "execution_status", "stuck", cipher)
          Loaded.put(dir, hex, entry)
          {entry, :stuck}

        :ok ->
          {entry, :ok}
      end
    end
  end

  # The tools that declare a `summary` parameter of their own
  # (`_tool_has_summary_param`), remembered from the last step's tools.
  defp summary_tools(tools) do
    for tool <- tools, own_summary?(tool), into: MapSet.new(), do: tool.name
  end

  defp own_summary?(tool) do
    schema =
      cond do
        tool.mcp != nil -> Object.get(tool.mcp.mcp_tool, "inputSchema")
        Object.get(tool.event, "kind") == "ClientTool" -> Object.get(tool.event, "input_schema")
        true -> nil
      end

    properties =
      case schema do
        %Object{} ->
          Object.get(schema, "properties")

        nil ->
          case Object.get(tool.event, "action_type") do
            nil -> nil
            action_type -> action_type |> Model.definition() |> Object.get("properties")
          end
      end

    match?(%Object{}, properties) and Object.has_key?(properties, "summary")
  rescue
    _ -> false
  end

  defp environment_message(text) do
    PyJSON.object(
      id: EventLog.uuid4(),
      timestamp: EventLog.timestamp(),
      source: "environment",
      llm_message:
        PyJSON.object(
          role: "user",
          content: [PyJSON.object(cache_prompt: false, type: "text", text: text)],
          thinking_blocks: []
        ),
      activated_skills: [],
      extended_content: [],
      kind: "MessageEvent"
    )
  end

  defp agent_call(hex, call, last_user_message_id, iteration) do
    # Telemetry.on_response's stats callback: each answered attempt is
    # recorded when it is answered, before a retry's wait, so a pause
    # or an interrupt during the wait finds it.
    # A reply with tool calls is recorded after its action events, as
    # Python's update lands when the batch releases the state lock.
    on_answer = fn response, info ->
      if response.tool_calls == [] do
        section(hex, fn dir, cipher, entry ->
          entry = record_stats(Path.join(dir, hex), entry, call, response, info, cipher)
          Loaded.put(dir, hex, entry)
          :ok
        end)
      end

      :ok
    end

    conv_dir = Path.join(Store.dir(), hex)
    on_event = fn data -> if text_delta?(data), do: EventLog.stream_activity(conv_dir) end
    result = Client.generate(call, on_answer: on_answer, on_event: on_event)

    outcome =
      section(hex, fn dir, cipher, entry ->
        after_step(dir, hex, cipher, entry, call, result, last_user_message_id, iteration + 1)
      end)

    if outcome == :continue, do: loop(hex, iteration + 1)
  end

  ## Condensation

  # The condenser's verdict on the view (`RollingCondenser.condense`):
  # nil, or what to summarize.
  defp condensation_plan(conv_dir, entry, ready) do
    condenser = Object.get(ready.agent, "condenser")
    view = branch_view(conv_dir, entry.state)

    case Condenser.requirement(condenser, view) do
      nil ->
        nil

      requirement ->
        case Condenser.plan(condenser, view) do
          {:ok, forgotten, offset} ->
            %{
              requirement: requirement,
              condenser: condenser,
              view: view,
              range: {forgotten, offset}
            }

          {:none, reason} ->
            Logger.debug("No condensation available: #{reason}")

            if requirement == :hard,
              do: %{requirement: :reset, condenser: condenser, view: view, range: {:none, reason}}
        end
    end
  end

  defp branch_view(conv_dir, state) do
    events = EventLog.read(conv_dir)

    leaf =
      EventLog.active_leaf(
        events,
        Model.get(state, "leaf_event_id"),
        Model.get(state, "head_is_empty")
      )

    events |> EventLog.active_branch(leaf) |> Condenser.view()
  end

  # get_condensation, or hard_context_reset (also when the summary call
  # fails under a hard requirement): `:condensed` with the Condensation
  # (and the summary call's stats) saved, `:uncondensed` (a soft
  # requirement that could not be met), or `:stop` (the run failed).
  # A condensation ends the step: the end-of-step check (`next/6`, the
  # iteration limit) decides whether another runs (`:continue`) or not
  # (`:condensed`).
  defp condense(hex, %{requirement: requirement} = plan, last_user_message_id, iteration) do
    attempt =
      case plan.range do
        {:none, reason} -> {:error, reason, []}
        {forgotten, offset} -> summarize(hex, plan.condenser, forgotten, offset, nil)
      end

    attempt =
      case {attempt, requirement} do
        {{:ok, _} = ok, _} -> ok
        {{:error, _, answered}, :soft} -> {:uncondensed, answered}
        {{:error, _, _} = error, _} -> hard_reset(hex, plan, error)
      end

    case attempt do
      {:uncondensed, answered} ->
        section(hex, fn dir, cipher, entry ->
          entry = record_summary_stats(Path.join(dir, hex), entry, answered, cipher)
          Loaded.put(dir, hex, entry)
          :uncondensed
        end)

      {:ok, {condensation, answered}} ->
        section(hex, fn dir, cipher, entry ->
          conv_dir = Path.join(dir, hex)
          {entry, _} = append(conv_dir, entry, condensation, cipher)
          entry = Loaded.put(dir, hex, entry)
          # The limit check comes first: at the limit, the summary's stats
          # land after the run's failure, as in Python.
          outcome = next(dir, hex, cipher, entry, last_user_message_id, iteration)
          entry = record_summary_stats(conv_dir, Loaded.get(dir, hex), answered, cipher)
          Loaded.put(dir, hex, entry)
          if outcome == :continue, do: :continue, else: :condensed
        end)

      {:error, message, answered} ->
        section(hex, fn dir, cipher, entry ->
          entry = record_summary_stats(Path.join(dir, hex), entry, answered, cipher)
          entry = Loaded.put(dir, hex, entry)
          fail(dir, hex, cipher, entry, "NoCondensationAvailableException", message)
          :stop
        end)
    end
  end

  # Telemetry.on_response for every answered summary attempt, retried and
  # failed ones included (`{call, {response, info}}` in order): one stats
  # update each.
  defp record_summary_stats(conv_dir, entry, answered, cipher) do
    Enum.reduce(answered, entry, fn {call, {response, info}}, entry ->
      record_stats(conv_dir, entry, call, response, info, cipher)
    end)
  end

  @doc """
  `LocalConversation.condense` on a loaded conversation, under its state
  lock (a running step finishes first): a `CondensationRequest`, then the
  condenser asked at once (the summary call made as `LLM.completion`
  makes it) over the view before any action still waiting for its result.
  `:ok`, `{:conflict, message}` (409, no condenser that handles requests)
  or `{:error, message}` (the summary could not be made: 500). The
  summary's usage is recorded only when the condenser's LLM is registered
  in this process (its agent got ready).
  """
  def condense_now(dir, hex, cipher) do
    conv_dir = Path.join(dir, hex)

    locked(conv_dir, fn ->
      entry = Loaded.get(dir, hex)

      condenser =
        entry.state |> Model.get("agent") |> Model.dump(:plaintext) |> Object.get("condenser")

      cond do
        not match?(%Object{}, condenser) ->
          {:conflict, "Cannot condense conversation: No condenser configured"}

        not Condenser.handles_requests?(condenser) ->
          {:conflict,
           "Cannot condense conversation: Condenser #{Condenser.class_name(condenser)} does not handle condensation requests"}

        true ->
          {entry, _} = append(conv_dir, entry, Condenser.request(), cipher)
          entry = Loaded.put(dir, hex, entry)
          view = branch_view(conv_dir, entry.state) |> before_pending()

          plan =
            case Condenser.plan(condenser, view) do
              {:ok, forgotten, offset} ->
                %{
                  requirement: :hard,
                  condenser: condenser,
                  view: view,
                  range: {forgotten, offset}
                }

              {:none, reason} ->
                %{requirement: :reset, condenser: condenser, view: view, range: {:none, reason}}
            end

          attempt =
            case plan.range do
              {:none, reason} -> {:error, reason, []}
              {forgotten, offset} -> summarize(hex, condenser, forgotten, offset, nil, true)
            end

          attempt = with {:error, _, _} = error <- attempt, do: hard_reset(hex, plan, error, true)

          case attempt do
            {:ok, {condensation, answered}} ->
              entry = Loaded.get(dir, hex)
              {entry, _} = append(conv_dir, entry, condensation, cipher)
              entry = record_summary_stats(conv_dir, entry, registered(entry, answered), cipher)
              Loaded.put(dir, hex, entry)
              :ok

            {:error, message, answered} ->
              entry = Loaded.get(dir, hex)
              entry = record_summary_stats(conv_dir, entry, registered(entry, answered), cipher)
              Loaded.put(dir, hex, entry)
              {:error, message}
          end
      end
    end)
  end

  # Only the attempts of an LLM registered in this process are metered.
  defp registered(entry, answered) do
    registry = Map.get(entry, :llm_registry, %{})

    Enum.filter(answered, fn {call, _} ->
      Map.has_key?(registry, Object.get(call.llm, "usage_id") || "default")
    end)
  end

  # Only the history before the first action still waiting for its result,
  # cut at a place the view can be cut.
  defp before_pending(view) do
    pending = Condenser.unmatched_action_ids(view.events)

    case Enum.find_index(view.events, &MapSet.member?(pending, Object.get(&1, "id"))) do
      nil ->
        view

      first ->
        cut =
          view.events
          |> Condenser.manipulation_indices()
          |> Enum.filter(&(&1 <= first))
          |> Enum.max()

        %{events: Enum.take(view.events, cut), request?: true}
    end
  end

  # hard_context_reset: everything after the system prompt summarized, each
  # event's text cut shorter (by hard_context_reset_context_scaling) after
  # each failed attempt. When every attempt fails, the first error stands
  # (`raise e` in RollingCondenser.condense), with every answered attempt.
  defp hard_reset(hex, plan, first_error, sync \\ false) do
    {forgotten, offset} = Condenser.reset_plan(plan.view)
    tries = Object.get(plan.condenser, "hard_context_reset_max_retries") || 5
    scaling = Object.get(plan.condenser, "hard_context_reset_context_scaling") || 0.8

    {:error, _, first_answered} = first_error

    cond do
      # _generate_condensation's assertion fails on no events, then the
      # longest event string is taken over an empty view: that ValueError
      # escapes (`raise hard_reset_exception from e`).
      forgotten == [] and plan.view.events == [] ->
        {:error, "max() iterable argument is empty", first_answered}

      # Every attempt fails the same assertion: the first error stands.
      forgotten == [] ->
        first_error

      true ->
        longest =
          plan.view.events
          |> Enum.map(&ActorBox.Tools.FileEditor.cp_length(event_string(&1)))
          |> Enum.max()

        Enum.reduce_while(1..tries, {nil, first_error, first_answered}, fn _,
                                                                           {max_length, _, before} ->
          case summarize(hex, plan.condenser, forgotten, offset, max_length, sync) do
            {:ok, {condensation, answered}} ->
              {:halt, {:ok, {condensation, before ++ answered}}}

            {:error, message, answered} ->
              {:cont,
               {trunc((max_length || longest) * scaling), {:error, message, nil},
                before ++ answered}}
          end
        end)
        |> case do
          {:ok, _} = ok -> ok
          {_, _, answered} -> {:error, elem(first_error, 1), answered}
        end
    end
  end

  # _agenerate_condensation: the condenser's LLM (not streaming) asked for
  # a summary of the forgotten events.
  defp summarize(hex, condenser, forgotten, offset, max_length, sync \\ false) do
    entry = Loaded.get(Store.dir(), hex)
    id = entry.state |> Model.get("id") |> to_string()

    call = %Call{
      llm: condenser |> Object.get("llm") |> Object.put("stream", false),
      messages: forgotten |> Enum.map(&event_string/1) |> Condenser.summary_messages(max_length),
      tools: [],
      sync: sync,
      context: %{session_id: id, prompt_cache_key: id}
    }

    case Client.generate(call) do
      {:ok, response, _info, metered} ->
        summary = if is_binary(response.content), do: response.content

        {:ok,
         {Condenser.condensation(forgotten, summary, offset, response.id),
          Enum.map(metered, &{call, &1})}}

      {:error, %Error{} = error} ->
        {:error, "Summarization LLM call failed: #{error.message}",
         Enum.map(error.answered || [], &{call, &1})}
    end
  end

  defp event_string(event), do: Condenser.event_string(event, &llm_message/1)

  defp llm_message(event) do
    [message | _] = to_message(event)
    Map.take(message, [:role, :content])
  end

  # RouterLLM._select_llm: the call goes to the selected route, and the
  # router remembers it (`last_selected_route_name`, set in place: no state
  # update; it is saved with the next change).
  defp route(entry, ready) do
    llm = Object.get(ready.agent, "llm")

    if Router.router?(llm) do
      {_name, routed, router} = Router.select(llm)
      agent = Model.get(entry.state, "agent")
      model = Model.get(agent, "llm")
      name = Object.get(router, "last_selected_route_name")
      model = Model.put(model, "last_selected_route_name", name)
      state = Model.put(entry.state, "agent", Model.put(agent, "llm", model))

      if id = Map.get(entry, :router_event),
        do:
          EventLog.route_chosen(
            Path.join(
              Store.dir(),
              state |> Model.get("id") |> to_string() |> String.replace("-", "")
            ),
            id,
            name
          )

      {%{entry | state: state}, %{ready | agent: Object.put(ready.agent, "llm", routed)}}
    else
      {entry, ready}
    end
  end

  defp call(conv_dir, entry, ready) do
    state = entry.state
    # The agent's messages come from the condensed view (View.from_events).
    messages = branch_view(conv_dir, state).events |> messages() |> trailing_user()
    id = Model.get(state, "id") |> to_string()

    %Call{
      llm: Object.get(ready.agent, "llm"),
      messages: messages,
      tools: ready.tools,
      context: %{session_id: id, prompt_cache_key: id}
    }
  end

  @trailing_nudge "Your previous response has already been delivered to the user. If the user sent a new message above that your previous response did not address, respond to it now. Otherwise, continue the task."

  # agent/utils._ensure_trailing_user_message: a history that ends with the
  # assistant (a message came during the model call, so it was saved before
  # the reply) gets a request-only user turn; it is not saved.
  defp trailing_user(messages) do
    case List.last(messages) do
      %{role: "assistant"} ->
        messages ++
          [
            %{
              role: "user",
              content: [%{type: "text", text: @trailing_nudge, cache_prompt: false}]
            }
          ]

      _ ->
        messages
    end
  end

  @convertible ~w(SystemPromptEvent MessageEvent ActionEvent ObservationEvent AgentErrorEvent UserRejectObservation CondensationSummaryEvent ReactionEvent)
  @error_header "[An error occurred during execution.]\n"

  # LLMConvertibleEvent.events_to_messages: user input that came during a
  # tool batch moved after it, a batch's actions one assistant message
  # (the refused calls' errors right after it), consecutive plain user
  # messages merged.
  @doc "`LLMConvertibleEvent.events_to_messages` over a log's events (the others skipped)."
  def llm_messages(events), do: messages(events)

  defp messages(events) do
    events
    |> Enum.filter(&(Object.get(&1, "kind") in @convertible))
    |> defer_batch_input()
    |> batches([])
    |> Enum.reduce([], fn message, acc ->
      case acc do
        [last | rest] ->
          if plain_user?(last) and plain_user?(message),
            do: [%{last | content: last.content ++ message.content} | rest],
            else: [message | acc]

        [] ->
          [message]
      end
    end)
    |> Enum.reverse()
  end

  defp plain_user?(message),
    do:
      message.role == "user" and not Map.has_key?(message, :tool_calls) and
        not Map.has_key?(message, :tool_call_id)

  defp batches([], acc), do: Enum.reverse(acc)

  defp batches([event | rest], acc) do
    if Object.get(event, "kind") == "ActionEvent" do
      {actions, errors, rest} = collect_batch(rest, event, [event], [], ToolCalls.batch_id(event))
      [first | _] = actions = Enum.reverse(actions)

      message = %{
        role: "assistant",
        content: Enum.map(Object.get(first, "thought") || [], &part/1),
        reasoning_content: Object.get(first, "reasoning_content"),
        thinking_blocks: Object.get(first, "thinking_blocks") || [],
        tool_calls: Enum.map(actions, &Object.get(&1, "tool_call"))
      }

      error_messages = errors |> Enum.reverse() |> Enum.flat_map(&to_message/1)
      batches(rest, Enum.reverse(error_messages) ++ [message | acc])
    else
      batches(rest, to_message(event) ++ acc)
    end
  end

  # The batch's actions (newest first), and the errors of refused calls,
  # each right after its own action.
  defp collect_batch([event | rest] = events, before, actions, errors, batch) do
    [previous | _] = actions

    case Object.get(event, "kind") do
      "ActionEvent" ->
        if ToolCalls.batch_id(event) == batch,
          do: collect_batch(rest, event, [event | actions], errors, batch),
          else: {actions, errors, events}

      "AgentErrorEvent" ->
        matches =
          before == previous and Object.get(previous, "action") == nil and
            case Object.get(event, "action_id") do
              nil -> Object.get(event, "tool_call_id") == Object.get(previous, "tool_call_id")
              id -> id == Object.get(previous, "id")
            end

        if matches,
          do: collect_batch(rest, event, actions, [event | errors], batch),
          else: {actions, errors, events}

      _ ->
        {actions, errors, events}
    end
  end

  defp collect_batch([], _before, actions, errors, _batch), do: {actions, errors, []}

  # _defer_batch_input.
  defp defer_batch_input(events) do
    {ordered, _, _, _} =
      events
      |> Enum.with_index()
      |> Enum.reduce({events, MapSet.new(), :none, nil}, fn {event, index},
                                                            {ordered, pending, batch, first} ->
        kind = Object.get(event, "kind")

        cond do
          kind == "ActionEvent" ->
            {pending, first} =
              if Object.get(event, "llm_response_id") != batch,
                do: {MapSet.new(), nil},
                else: {pending, first}

            {ordered, MapSet.put(pending, Object.get(event, "tool_call_id")),
             Object.get(event, "llm_response_id"), first}

          MapSet.size(pending) > 0 and kind == "MessageEvent" and
              Object.get(event, "source") == "user" ->
            {ordered, pending, batch, first || index}

          kind in ["ObservationEvent", "AgentErrorEvent", "UserRejectObservation"] and
              MapSet.member?(pending, Object.get(event, "tool_call_id")) ->
            pending = MapSet.delete(pending, Object.get(event, "tool_call_id"))

            if MapSet.size(pending) == 0 and first != nil do
              span = Enum.slice(ordered, first..index)

              {moved, kept} =
                Enum.split_with(span, &(Object.get(&1, "kind") == "MessageEvent"))

              ordered =
                Enum.take(ordered, first) ++ kept ++ moved ++ Enum.drop(ordered, index + 1)

              {ordered, pending, batch, nil}
            else
              {ordered, pending, batch, first}
            end

          true ->
            {ordered, MapSet.new(), batch, nil}
        end
      end)

    ordered
  end

  defp to_message(event) do
    case Object.get(event, "kind") do
      "CondensationSummaryEvent" ->
        [
          %{
            role: "user",
            content: [%{type: "text", text: Object.get(event, "summary"), cache_prompt: false}]
          }
        ]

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

      "ObservationEvent" ->
        observation = Object.get(event, "observation")
        extended = Enum.map(Object.get(event, "extended_content") || [], &part/1)

        content =
          if Object.get(observation, "kind") == "TerminalObservation" do
            # TerminalObservation.to_llm_content: one text built from the
            # output and the prompt's metadata (its truncation saves the
            # full text under the conversation's observations/).
            Enum.map(
              ActorBox.Tools.Terminal.llm_content(observation),
              &%{type: "text", text: &1, cache_prompt: false}
            ) ++ extended
          else
            header =
              if Object.get(observation, "is_error") == true,
                do: [%{type: "text", text: @error_header, cache_prompt: false}],
                else: []

            header ++ Enum.map(Object.get(observation, "content") || [], &part/1) ++ extended
          end

        [tool_message(event, content)]

      "AgentErrorEvent" ->
        [
          tool_message(event, [
            %{type: "text", text: Object.get(event, "error"), cache_prompt: false}
          ])
        ]

      "ReactionEvent" ->
        [
          %{
            role: "user",
            content: [%{type: "text", text: Reactions.llm_text(event), cache_prompt: false}]
          }
        ]

      "UserRejectObservation" ->
        text = "Action rejected: #{Object.get(event, "rejection_reason")}"
        [tool_message(event, [%{type: "text", text: text, cache_prompt: false}])]
    end
  end

  defp tool_message(event, content),
    do: %{
      role: "tool",
      content: content,
      tool_call_id: Object.get(event, "tool_call_id"),
      name: Object.get(event, "tool_name")
    }

  # Text parts; an image part (the model's vision is off) is dropped when
  # the message is serialized.
  defp part(content) do
    case Object.get(content, "type") do
      "image" ->
        %{type: "image", image_urls: Object.get(content, "image_urls"), cache_prompt: false}

      _ ->
        %{type: "text", text: Object.get(content, "text"), cache_prompt: false}
    end
  end

  # The rest of Agent.astep and the run loop, with the lock held again.
  # _arequires_user_confirmation, then the batch. With an analyzer the
  # stats land as the verdict's secrets are masked (the lock let go), so
  # before its SecurityAnalysisEvent; a step that waits keeps the lock to
  # its end, so without an analyzer they land after the waiting status;
  # otherwise when the batch lets go of the lock, before the results.
  defp confirm(dir, hex, cipher, entry, actions, call, stats, last_user_message_id, iteration) do
    conv_dir = Path.join(dir, hex)

    case Confirmation.analyze(entry.state, actions, call.tools) do
      {:not_ported, kind} ->
        entry = stats.(entry)

        fail(
          dir,
          hex,
          cipher,
          entry,
          "NotImplementedError",
          "Not implemented in actor-box yet: the #{kind} security analyzer"
        )

        :stop

      {risks, analysis} ->
        entry =
          if analysis do
            entry = stats.(entry)
            {entry, _} = append(conv_dir, entry, analysis, cipher)
            entry
          else
            entry
          end

        policy = entry.state |> Model.get("confirmation_policy") |> Model.dump(:plaintext)

        if Confirmation.confirm?(policy, risks) do
          entry =
            Lifecycle.set_field(
              conv_dir,
              entry,
              "execution_status",
              "waiting_for_confirmation",
              cipher
            )

          entry = if analysis, do: entry, else: stats.(entry)
          Loaded.put(dir, hex, entry)
          :stop
        else
          entry = if analysis, do: entry, else: stats.(entry)
          entry = Loaded.put(dir, hex, entry)
          entry = run_batch(dir, hex, cipher, entry, actions)
          next(dir, hex, cipher, entry, last_user_message_id, iteration)
        end
    end
  end

  defp after_step(dir, hex, cipher, entry, call, result, last_user_message_id, iteration) do
    conv_dir = Path.join(dir, hex)

    case result do
      {:ok, response, info, _metered} ->
        # Every answered attempt was metered as it was answered (on_answer).
        cond do
          response.tool_calls != [] ->
            # LLMResponseType.TOOL_CALLS: the action events (and the
            # errors of refused calls), the stats, then the batch.
            analyzer = Model.get(entry.state, "security_analyzer") != nil

            case ToolCalls.events(response, info, call.tools, analyzer: analyzer) do
              {:ok, events} ->
                {entry, written} =
                  Enum.reduce(events, {entry, []}, fn event, {entry, acc} ->
                    {entry, event} = pre_tool_hooks(conv_dir, entry, event, cipher)
                    {entry, event} = append(conv_dir, entry, event, cipher)
                    {entry, [event | acc]}
                  end)

                actions =
                  written
                  |> Enum.reverse()
                  |> Enum.filter(
                    &(Object.get(&1, "kind") == "ActionEvent" and Object.get(&1, "action") != nil)
                  )

                stats = &record_stats(conv_dir, &1, call, response, info, cipher)

                confirm(
                  dir,
                  hex,
                  cipher,
                  entry,
                  actions,
                  call,
                  stats,
                  last_user_message_id,
                  iteration
                )

              {:not_ported, name} ->
                entry = record_stats(conv_dir, entry, call, response, info, cipher)

                fail(
                  dir,
                  hex,
                  cipher,
                  entry,
                  "NotImplementedError",
                  "Not implemented in actor-box yet: executing the #{name} tool"
                )

                :stop
            end

          is_binary(response.content) and String.trim(response.content) != "" ->
            # LLMResponseType.CONTENT: the reply, then finished.
            response = mask_response(response, conv_dir, entry.state)
            {entry, _} = append(conv_dir, entry, agent_message(response, info), cipher)
            entry = Lifecycle.set_field(conv_dir, entry, "execution_status", "finished", cipher)
            entry = Loaded.put(dir, hex, entry)
            next(dir, hex, cipher, entry, last_user_message_id, iteration)

          true ->
            # REASONING_ONLY or EMPTY (an answer cut off by the token cap):
            # the message, then the corrective nudge; the run goes on.
            response = mask_response(response, conv_dir, entry.state)
            {entry, _} = append(conv_dir, entry, agent_message(response, info), cipher)
            {entry, _} = append(conv_dir, entry, nudge(), cipher)
            entry = Loaded.put(dir, hex, entry)
            next(dir, hex, cipher, entry, last_user_message_id, iteration)
        end

      {:error, %Error{kind: kind} = error}
      when kind in [:context_window, :malformed_history] ->
        # The provider refused the history (too long, or malformed): with a
        # condenser that handles requests, a CondensationRequest and the
        # run goes on (the next step condenses); otherwise the error.
        if Condenser.handles_requests?(
             Object.get(Model.dump(Model.get(entry.state, "agent"), :plaintext), "condenser")
           ) do
          Logger.warning("LLM raised #{Error.code(error)}, triggering condensation")
          {entry, _} = append(conv_dir, entry, Condenser.request(), cipher)
          entry = Loaded.put(dir, hex, entry)
          next(dir, hex, cipher, entry, last_user_message_id, iteration)
        else
          fail(dir, hex, cipher, entry, Error.code(error), error.message)
          :stop
        end

      {:error, %Error{kind: :content_policy} = error} ->
        # A content-filter block is deterministic: the SDK nudges the model
        # to rephrase and the run goes on.
        Logger.warning("LLM output blocked by content filter: #{error.message}")
        {entry, _} = append(conv_dir, entry, content_filter_nudge(), cipher)
        entry = Loaded.put(dir, hex, entry)
        next(dir, hex, cipher, entry, last_user_message_id, iteration)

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

  # A step's tool batch, run holding the state lock (as Python's step
  # does), marked so that a pause meanwhile is parked rather than waiting;
  # a parked pause is applied as the batch ends (_apply_pending_pause), its
  # PauseEvent after the results.
  defp run_batch(dir, hex, cipher, entry, actions) do
    key = Path.expand(Path.join(dir, hex))
    GenServer.call(__MODULE__, {:step, key, self()})

    entry =
      try do
        execute_batch(dir, hex, cipher, entry, actions)
      catch
        kind, reason ->
          {_pause, inbox} = GenServer.call(__MODULE__, {:step_end, key})
          if entry = Loaded.get(dir, hex), do: drain_inbox(dir, hex, cipher, entry, inbox)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    {pause, inbox} = GenServer.call(__MODULE__, {:step_end, key})
    entry = drain_inbox(dir, hex, cipher, entry, inbox)
    if pause, do: pause_entry(dir, hex, cipher, entry), else: entry
  end

  # _drain_inbox: the messages parked during the step saved in arrival
  # order (one already saved under its message_id is not saved again).
  defp drain_inbox(dir, hex, cipher, entry, inbox) do
    Enum.reduce(inbox, entry, fn {message, message_id, author, sender}, entry ->
      case deliver(dir, hex, cipher, entry, message, message_id, author, sender) do
        {:ok, entry} -> entry
        {:error, _} -> entry
      end
    end)
  end

  @doc """
  `LocalConversation.send_message`'s `_park_or_lock_state`: while a step
  of a run holds the state lock through its tools, the message (a
  plaintext `Message` dump) is parked for the step to save when it ends
  (`:parked`); `:not_held` otherwise.
  """
  def park_message(conv_dir, %Object{} = message, message_id, author \\ nil, sender \\ nil),
    do:
      GenServer.call(
        __MODULE__,
        {:park_message, Path.expand(conv_dir), {message, message_id, author, sender}}
      )

  defp tags_object(%Model{} = tags), do: Model.dump(tags, :plaintext)
  defp tags_object(tags), do: tags

  # _aexecute_actions: the batch cut after a finish, each action run in
  # order and its result appended; a finish ends the run.
  defp execute_batch(dir, hex, cipher, entry, actions) do
    conv_dir = Path.join(dir, hex)
    {actions, finish} = ToolCalls.truncate_at_finish(actions)

    sources = SecretRegistry.sources(entry.state)

    # _aexecute_actions: the lookups resolved before the batch, so masking
    # finds them cached.
    SecretRegistry.resolve_uncached(Path.expand(conv_dir), sources)

    context = %{
      conv_dir: conv_dir,
      working_dir: entry.state |> Model.get("workspace") |> Model.get("working_dir"),
      # The project tools read the project from the tags (conv_state.tags).
      tags: tags_object(Model.get(entry.stored, "tags")),
      sources: sources,
      skills: context_skills(entry.state),
      # The reaction tools read the conversation (the view only by id).
      state: entry.state,
      view: fn -> branch_view(conv_dir, entry.state).events end
    }

    # _ActionBatch.prepare: the actions a PreToolUse hook blocked are
    # taken out of the state (each a state update) and not run.
    {entry, blocked} =
      Enum.reduce(actions, {entry, %{}}, fn action, {entry, blocked} ->
        id = Object.get(action, "id")

        case Object.get(Model.get(entry.state, "blocked_actions") || %Object{}, id) do
          nil ->
            {entry, blocked}

          reason ->
            {pop_blocked(conv_dir, entry, "blocked_actions", id, cipher),
             Map.put(blocked, id, reason)}
        end
      end)

    executable = Enum.reject(actions, &Map.has_key?(blocked, Object.get(&1, "id")))
    results = Enum.zip(executable, Enum.map(executable, &ToolCalls.execute(&1, context)))
    {ends_turn, results} = ToolCalls.ends_turn(results)
    by_id = Map.new(results, fn {action, event} -> {Object.get(action, "id"), event} end)

    # _ActionBatch.emit: in the actions' order, a blocked one's rejection.
    results =
      for action <- actions do
        case Map.fetch(blocked, Object.get(action, "id")) do
          {:ok, reason} -> {action, {:blocked, reason}}
          :error -> {action, Map.fetch!(by_id, Object.get(action, "id"))}
        end
      end

    entry =
      Enum.reduce(results, entry, fn
        {action, {:blocked, reason}}, entry ->
          Logger.info("Action '#{Object.get(action, "tool_name")}' blocked by hook: #{reason}")
          {entry, _} = append(conv_dir, entry, hook_rejection(action, reason), cipher)
          entry

        {action, event}, entry ->
          {entry, event} = inject_path_rules(entry, action, event, context.working_dir)
          entry = record_invocation(conv_dir, entry, event, cipher)
          {entry, event} = post_tool_hooks(conv_dir, entry, action, event, cipher)
          {entry, _} = append(conv_dir, entry, event, cipher)

          # Observation.follow_up_events, right after it (the agent's reaction).
          event
          |> Object.get("observation")
          |> Reactions.follow_up()
          |> Enum.reduce(entry, fn follow_up, entry ->
            {entry, _} = append(conv_dir, entry, follow_up, cipher)
            entry
          end)
      end)

    # A finish a hook blocked does not finish.
    finish = finish and not Map.has_key?(blocked, Object.get(List.last(actions), "id"))

    entry =
      if finish or ends_turn,
        do: Lifecycle.set_field(conv_dir, entry, "execution_status", "finished", cipher),
        else: entry

    Loaded.put(dir, hex, entry)
  end

  ## Hooks (HookEventProcessor)

  # The conversation's hooks once its plugins are loaded (the processor
  # exists from _ensure_plugins_loaded on), as a dump.
  defp hook_config(entry) do
    with true <- Map.get(entry, :plugins_loaded, false),
         %Model{} = config <- Model.get(entry.state, "hook_config") do
      Model.dump(config, :plaintext)
    else
      _ -> nil
    end
  end

  defp hook_context(entry) do
    %{
      working_dir: entry.state |> Model.get("workspace") |> Model.get("working_dir"),
      session_id: to_string(Model.get(entry.state, "id"))
    }
  end

  # Each hook's HookExecutionEvent, in order.
  defp emit_hook_events(conv_dir, entry, event, results, opts, cipher) do
    Enum.reduce(results, entry, fn {hook, result}, entry ->
      {entry, _} =
        append(conv_dir, entry, Hooks.execution_event(event, hook, result, opts), cipher)

      entry
    end)
  end

  # The event as it will be written: its parent the leaf before its hooks'
  # events (the tree stamps an event before the hooks see it).
  defp prestamped(conv_dir, entry, event) do
    EventLog.prestamp(
      conv_dir,
      event,
      Model.get(entry.state, "leaf_event_id"),
      Model.get(entry.state, "head_is_empty")
    )
  end

  # _ensure_plugins_loaded: the conversation's hook_config in the state,
  # then its SessionStart hooks; their additional context waits for the
  # system prompt (inject_pending_additional_context).
  defp load_hooks(conv_dir, entry, cipher) do
    case Model.get(entry.stored, "hook_config") do
      nil ->
        entry

      config ->
        entry = Lifecycle.set_field(conv_dir, entry, "hook_config", config, cipher)
        dump = Model.dump(config, :plaintext)
        hooks = Hooks.for_event(dump, "session_start", nil)

        results =
          Hooks.run_all(hooks, %{event_type: "SessionStart"}, hook_context(entry), false)

        entry = emit_hook_events(conv_dir, entry, "session_start", results, [], cipher)

        for {_hook, result} <- results,
            result.error,
            do: Logger.warning("SessionStart hook error: #{result.error}")

        context =
          for {_hook, r} <- results,
              r.additional_context not in [nil, ""],
              do: r.additional_context

        Map.update(entry, :hook_session_context, context, &(&1 ++ context))
    end
  end

  # inject_pending_additional_context: one environment message, after the
  # system prompt.
  defp inject_session_context(conv_dir, entry, cipher) do
    case Map.get(entry, :hook_session_context, []) do
      [] ->
        entry

      context ->
        entry = Map.put(entry, :hook_session_context, [])

        message = environment_message(Enum.join(context, "\n"))

        {entry, _} = append(conv_dir, entry, message, cipher)
        entry
    end
  end

  # _handle_user_prompt_submit: the message's hooks; a block is kept in
  # the state (the step skips the message), their context extends it.
  defp user_prompt_hooks(conv_dir, entry, event, message, cipher) do
    config = hook_config(entry)

    if Hooks.any?(config, "user_prompt_submit") do
      event = prestamped(conv_dir, entry, event)

      text =
        for part <- Object.get(message, "content") || [],
            Object.get(part, "type") == "text",
            into: "",
            do: Object.get(part, "text") || ""

      hooks = Hooks.for_event(config, "user_prompt_submit", nil)

      results =
        Hooks.run_all(
          hooks,
          %{event_type: "UserPromptSubmit", message: text},
          hook_context(entry),
          true
        )

      id = Object.get(event, "id")

      entry =
        emit_hook_events(
          conv_dir,
          entry,
          "user_prompt_submit",
          results,
          [message_id: id, hook_input: PyJSON.object(message: text)],
          cipher
        )

      entry =
        if Enum.all?(results, fn {_, r} -> Hooks.continue?(r) end) do
          entry
        else
          reason = Hooks.blocking_reason(results) || "Blocked by hook"
          Logger.warning("Hook blocked user message: #{reason}")
          block(conv_dir, entry, "blocked_messages", id, reason, cipher)
        end

      context =
        for {_, r} <- results, r.additional_context not in [nil, ""], do: r.additional_context

      event =
        if context == [] do
          event
        else
          part = PyJSON.object(cache_prompt: false, type: "text", text: Enum.join(context, "\n"))

          Object.put(
            event,
            "extended_content",
            (Object.get(event, "extended_content") || []) ++ [part]
          )
        end

      {entry, event}
    else
      {entry, event}
    end
  end

  # _handle_pre_tool_use: an action's hooks; a block is kept in the state
  # (the batch rejects the action instead of running it).
  defp pre_tool_hooks(conv_dir, entry, event, cipher) do
    config = hook_config(entry)

    if Object.get(event, "kind") == "ActionEvent" and Object.get(event, "action") != nil and
         Hooks.any?(config, "pre_tool_use") do
      event = prestamped(conv_dir, entry, event)
      tool = Object.get(event, "tool_name")
      input = full_dump(Object.get(event, "action"))
      hooks = Hooks.for_event(config, "pre_tool_use", tool)

      if Enum.any?(hooks, &(Object.get(&1, "async_") == true)) do
        Logger.warning("Async hooks in PreToolUse cannot block tool execution.")
      end

      results =
        if hooks == [],
          do: [],
          else:
            Hooks.run_all(
              hooks,
              %{event_type: "PreToolUse", tool_name: tool, tool_input: input},
              hook_context(entry),
              true
            )

      id = Object.get(event, "id")

      entry =
        emit_hook_events(
          conv_dir,
          entry,
          "pre_tool_use",
          results,
          [
            tool_name: tool,
            action_id: id,
            hook_input: PyJSON.object(tool_name: tool, tool_input: input)
          ],
          cipher
        )

      entry =
        if Enum.all?(results, fn {_, r} -> Hooks.continue?(r) end) do
          entry
        else
          reason = Hooks.blocking_reason(results) || "Blocked by hook"
          Logger.warning("Hook blocked action #{tool}: #{reason}")
          block(conv_dir, entry, "blocked_actions", id, reason, cipher)
        end

      {entry, event}
    else
      {entry, event}
    end
  end

  # _handle_post_tool_use: an observation's hooks (they cannot block).
  defp post_tool_hooks(conv_dir, entry, action, event, cipher) do
    config = hook_config(entry)

    if Object.get(event, "kind") == "ObservationEvent" and Hooks.any?(config, "post_tool_use") do
      event = prestamped(conv_dir, entry, event)
      tool = Object.get(event, "tool_name")
      input = full_dump(Object.get(action, "action"))
      response = full_dump(Object.get(event, "observation"))
      hooks = Hooks.for_event(config, "post_tool_use", tool)

      results =
        if hooks == [],
          do: [],
          else:
            Hooks.run_all(
              hooks,
              %{
                event_type: "PostToolUse",
                tool_name: tool,
                tool_input: input,
                tool_response: response
              },
              hook_context(entry),
              false
            )

      entry =
        emit_hook_events(
          conv_dir,
          entry,
          "post_tool_use",
          results,
          [
            tool_name: tool,
            action_id: Object.get(action, "id"),
            hook_input: PyJSON.object(tool_name: tool, tool_input: input, tool_response: response)
          ],
          cipher
        )

      for {_hook, result} <- results,
          result.error,
          do: Logger.warning("PostToolUse hook error: #{result.error}")

      {entry, event}
    else
      {entry, event}
    end
  end

  # model_dump() of an action or observation: every field, None ones too;
  # one no model here describes is given as saved.
  defp full_dump(%Object{} = value) do
    kind = Object.get(value, "kind")

    with true <- is_binary(kind),
         {:ok, model} <- Model.validate(kind, Object.delete(value, "kind")) do
      Model.dump(model, :plaintext)
    else
      _ -> value
    end
  rescue
    _ -> value
  end

  defp full_dump(_value), do: PyJSON.object([])

  defp block(conv_dir, entry, field, id, reason, cipher) do
    current = Model.get(entry.state, field) || %Object{}
    Lifecycle.set_field(conv_dir, entry, field, Object.put(current, id, reason), cipher)
  end

  defp pop_blocked(conv_dir, entry, field, id, cipher) do
    current = Model.get(entry.state, field) || %Object{}
    Lifecycle.set_field(conv_dir, entry, field, Object.delete(current, id), cipher)
  end

  defp last_message(entry), do: Model.get(entry.state, "last_user_message_id")

  # The step's check: the last user message's block, when it has one.
  defp blocked_message(entry) do
    case last_message(entry) do
      nil -> nil
      id -> Object.get(Model.get(entry.state, "blocked_messages") || %Object{}, id)
    end
  end

  defp stop_hooks?(conv_dir, entry) do
    Hooks.any?(hook_config(entry), "stop") and AskUser.pending(conv_dir, entry.state) == nil
  end

  # handle_stop_results, once the lock is back: nothing when the run is no
  # longer finished (the loop looks again); otherwise each hook's event,
  # and a denial's feedback to the model with the run going on.
  defp after_stop_hooks(dir, hex, cipher, entry, results) do
    conv_dir = Path.join(dir, hex)

    if status(entry) != "finished" do
      :continue
    else
      entry =
        emit_hook_events(
          conv_dir,
          entry,
          "stop",
          results,
          [hook_input: PyJSON.object(reason: "agent_finished")],
          cipher
        )

      for {_hook, result} <- results,
          result.error,
          do: Logger.warning("Stop hook error: #{result.error}")

      if Enum.all?(results, fn {_, r} -> Hooks.continue?(r) end) do
        Loaded.put(dir, hex, entry)
        :stop
      else
        reason = Hooks.blocking_reason(results)
        Logger.info("Stop hook denied stopping: #{reason}")

        parts =
          for {_, r} <- results, r.additional_context not in [nil, ""], do: r.additional_context

        feedback = if parts != [], do: Enum.join(parts, "\n"), else: reason

        entry =
          if feedback not in [nil, ""] do
            {entry, _} =
              append(
                conv_dir,
                entry,
                environment_message("[Stop hook feedback] #{feedback}"),
                cipher
              )

            entry
          else
            entry
          end

        entry = Lifecycle.set_field(conv_dir, entry, "execution_status", "running", cipher)
        Loaded.put(dir, hex, entry)
        :continue
      end
    end
  end

  # UserRejectObservation for an action a hook blocked.
  defp hook_rejection(action, reason) do
    PyJSON.object(
      id: EventLog.uuid4(),
      timestamp: EventLog.timestamp(),
      source: "environment",
      tool_name: Object.get(action, "tool_name"),
      tool_call_id: Object.get(action, "tool_call_id"),
      rejection_reason: reason,
      rejection_source: "hook",
      action_id: Object.get(action, "id"),
      kind: "UserRejectObservation"
    )
  end

  # AgentContext.get_user_message_suffix: skills whose keywords the message
  # holds (not activated before) and the context's `user_message_suffix`, as
  # one text part; `{extended_content, activated names}`.
  defp user_message_suffix(state, message) do
    agent = state |> Model.get("agent") |> Model.dump(:plaintext)

    case Object.get(agent, "agent_context") do
      %Object{} = context ->
        skip = Model.get(state, "activated_knowledge_skills") || []

        suffix =
          case Object.get(context, "user_message_suffix") do
            text when is_binary(text) ->
              if Frontmatter.py_strip(text) != "", do: Frontmatter.py_strip(text)

            _ ->
              nil
          end

        query =
          (Object.get(message, "content") || [])
          |> Enum.filter(&(Object.get(&1, "type") == "text"))
          |> Enum.map_join("\n", &Object.get(&1, "text"))
          |> Frontmatter.py_strip()

        skills =
          state |> Model.get("agent") |> Model.get("agent_context") |> Model.get("skills")

        triggered =
          if query == "",
            do: [],
            else:
              for(
                skill <- skills,
                trigger = Skill.match_trigger(skill, query),
                trigger != nil and Model.get(skill, "name") not in skip,
                do: {Model.get(skill, "name"), trigger, skill}
              )

        text =
          case triggered do
            [] ->
              suffix

            _ ->
              knowledge =
                Prompt.skill_knowledge(
                  Enum.map(triggered, fn {_, trigger, skill} ->
                    {trigger, Model.get(skill, "content"), Model.get(skill, "source")}
                  end)
                )

              if suffix, do: knowledge <> "\n" <> suffix, else: knowledge
          end

        extended =
          if text,
            do: [PyJSON.object(cache_prompt: false, type: "text", text: text)],
            else: []

        {extended, Enum.map(triggered, &elem(&1, 0))}

      _ ->
        {[], []}
    end
  end

  # LocalConversation._maybe_inject_path_rules: an observation of an action
  # with a `path` in the workspace gets the path rules (PathTrigger skills)
  # that match it, each once per conversation (`activated_path_rules`).
  defp inject_path_rules(entry, action_event, event, working_dir) do
    context = entry.state |> Model.get("agent") |> Model.get("agent_context")

    with "ObservationEvent" <- Object.get(event, "kind"),
         %Model{} <- context,
         %Object{} = action <- Object.get(action_event, "action"),
         raw when is_binary(raw) and raw != "" <- Object.get(action, "path"),
         path when is_binary(path) <- touched_rule_path(raw, working_dir) do
      skip = Model.get(entry.state, "activated_path_rules") || []

      rules =
        for skill <- Model.get(context, "skills"),
            Model.get(skill, "name") not in skip,
            pattern = Skill.match_path_trigger(skill, path),
            pattern != nil,
            do: {Model.get(skill, "name"), pattern, skill}

      if rules == [] do
        {entry, event}
      else
        text =
          Enum.map_join(rules, "\n", fn {_, pattern, skill} ->
            location =
              case Model.get(skill, "source") do
                source when source not in [nil, ""] -> "Rule location: #{source}\n"
                _ -> ""
              end

            "<EXTRA_INFO>\nThe following rule applies because a file you touched matches \"#{pattern}\". Follow it when working with matching files.\n" <>
              location <> "\n#{Model.get(skill, "content")}\n</EXTRA_INFO>"
          end)

        extended =
          (Object.get(event, "extended_content") || []) ++
            [PyJSON.object(cache_prompt: false, type: "text", text: text)]

        state =
          Model.put(entry.state, "activated_path_rules", skip ++ Enum.map(rules, &elem(&1, 0)))

        {%{entry | state: state}, Object.put(event, "extended_content", extended)}
      end
    else
      _ -> {entry, event}
    end
  end

  # _touched_rule_path: a relative path as given, an absolute one relative to
  # the workspace (lexically, then resolved), nil outside it.
  defp touched_rule_path(raw, working_dir) do
    path = SkillPaths.py(raw)

    cond do
      not String.starts_with?(path, "/") ->
        path

      working_dir && SkillPaths.relative?(path, working_dir) ->
        SkillPaths.relative_to(path, working_dir)

      working_dir &&
          SkillPaths.relative?(SkillPaths.resolve(raw), SkillPaths.resolve(working_dir)) ->
        SkillPaths.relative_to(SkillPaths.resolve(raw), SkillPaths.resolve(working_dir))

      true ->
        nil
    end
  end

  # The agent context's skill dumps (plaintext).
  defp context_skills(state) do
    agent = state |> Model.get("agent") |> Model.dump(:plaintext)

    case Object.get(agent, "agent_context") do
      %Object{} = context -> Object.get(context, "skills") || []
      _ -> []
    end
  end

  # InvokeSkillExecutor._record_invocation: a rendered skill's name added to
  # the state's `invoked_skills` (once). An in-place append in Python: no
  # state update event, saved with the state's next change.
  defp record_invocation(_conv_dir, entry, event, _cipher) do
    observation = Object.get(event, "observation")

    with "invoke_skill" <- Object.get(event, "tool_name"),
         %Object{} <- observation,
         false <- Object.get(observation, "is_error"),
         name when is_binary(name) <- Object.get(observation, "skill_name"),
         invoked = Model.get(entry.state, "invoked_skills") || [],
         false <- name in invoked do
      %{entry | state: Model.put(entry.state, "invoked_skills", invoked ++ [name])}
    else
      _ -> entry
    end
  end

  # The conversation's secret values (static ones; a lookup secret is not
  # resolved here), in the registry's order.
  defp pending(conv_dir, entry) do
    state = entry.state
    events = EventLog.read(conv_dir)

    leaf =
      EventLog.active_leaf(
        events,
        Model.get(state, "leaf_event_id"),
        Model.get(state, "head_is_empty")
      )

    events |> EventLog.active_branch(leaf) |> ToolCalls.unmatched()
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

  # ResponseDispatchMixin._mask_secrets, for a reply that calls no tool:
  # the secrets' values masked in its text, its reasoning and its thinking
  # blocks (a block whose text changed loses its signature).
  defp mask_response(response, conv_dir, state) do
    values = SecretRegistry.resolve_uncached(Path.expand(conv_dir), SecretRegistry.sources(state))
    mask = &ActorBox.Tools.Terminal.mask(&1, values)

    if values == [] do
      response
    else
      %{
        response
        | content:
            if(is_binary(response.content), do: mask.(response.content), else: response.content),
          reasoning_content:
            if(response.reasoning_content not in [nil, ""],
              do: mask.(response.reasoning_content),
              else: response.reasoning_content
            ),
          thinking_blocks:
            Enum.map(response.thinking_blocks, fn block ->
              text = Object.get(block, "thinking")

              if Object.get(block, "type") == "thinking" and is_binary(text) and
                   mask.(text) != text,
                 do: block |> Object.put("thinking", mask.(text)) |> Object.put("signature", nil),
                 else: block
            end)
      }
    end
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

  @content_filter_nudge "Your previous response was blocked by the model's content filter. " <>
                          "Please continue, rephrasing to avoid the flagged content."

  defp content_filter_nudge do
    nudge()
    |> Object.put("source", "user")
    |> Object.put(
      "llm_message",
      PyJSON.object(
        role: "user",
        content: [PyJSON.object(cache_prompt: false, type: "text", text: @content_filter_nudge)],
        thinking_blocks: []
      )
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
  ## The automatic title (ActorBox.Conversations.AutoTitle)

  @doc "Claim the conversation's title generation: false if one is going."
  def claim_title(conv_dir), do: :ets.insert_new(@table, {{:title, Path.expand(conv_dir)}, nil})

  @doc "The process making the title of the conversation (while it is claimed)."
  def title_task(conv_dir, pid),
    do: :ets.update_element(@table, {:title, Path.expand(conv_dir)}, {2, pid})

  @doc "The title generation of the conversation is over."
  def release_title(conv_dir), do: :ets.delete(@table, {:title, Path.expand(conv_dir)})

  @doc """
  An answer of a call made outside the run (the title's), metered in the
  conversation's stats as `Telemetry.on_response` does when its LLM's
  usage id is registered there: the update is logged, and the state saved
  with the next change (nothing else saves it).
  """
  def record_answer(dir, hex, call, response, info) do
    section(dir, hex, fn dir, cipher, entry ->
      if registered?(entry, call.llm) do
        entry = record_stats(Path.join(dir, hex), entry, call, response, info, cipher, false)
        Loaded.put(dir, hex, entry)
      end

      :ok
    end)

    :ok
  end

  @doc """
  As `record_answer/5`, but only into the conversation as it is loaded now
  (a goal judge's answer): checked under its state lock and lease, and
  never woken. One closed meanwhile, or idle past the TTL (closed by this
  check), keeps no trace of the answer.
  """
  def record_loaded_answer(dir, hex, call, response, info) do
    conv_dir = Path.join(dir, hex)

    locked(conv_dir, fn ->
      Lease.with_lease(conv_dir, fn ->
        with %{} = entry <- Loaded.get(dir, hex),
             true <- registered?(entry, call.llm) do
          {_dir, cipher, _catalog} = ActorBox.Conversations.API.catalog()
          entry = record_stats(conv_dir, entry, call, response, info, cipher, false)
          Loaded.put(dir, hex, entry)
        end
      end)
    end)

    :ok
  end

  # Only an LLM the conversation registered (its usage id in the stats) is
  # metered; a title profile with a usage id of its own is not.
  defp registered?(entry, llm) do
    # An LLM in the conversation's registry (a router's route, say) has its
    # stats callback too, even when its usage is not in the stats yet.
    Map.has_key?(Map.get(entry, :llm_registry, %{}), Object.get(llm, "usage_id") || "default") or
      in_stats?(entry, llm)
  end

  defp in_stats?(entry, llm) do
    usage =
      entry.state
      |> Model.get("stats")
      |> Model.dump(:plaintext)
      |> Object.get("usage_to_metrics")

    Object.has_key?(usage || %Object{}, Object.get(llm, "usage_id") || "default")
  end

  @doc """
  The title call failed (`AutoTitleSubscriber._on_title_error`): a
  `ConversationErrorEvent`, while the conversation has no title. The
  status is left as it is.
  """
  def title_error(dir, hex, code, detail) do
    section(dir, hex, fn dir, cipher, entry ->
      if Model.get(entry.stored, "title") == nil do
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

        {entry, _} = append(Path.join(dir, hex), entry, event, cipher)
        Loaded.put(dir, hex, entry)
      end

      :ok
    end)

    :ok
  end

  @doc "Log `event` in the loaded conversation of `entry` (under its lock): the entry after."
  def append_event(dir, hex, entry, event, cipher) do
    {entry, _} = append(Path.join(dir, hex), entry, event, cipher)
    Loaded.put(dir, hex, entry)
  end

  @doc "`append_event/5`, with the event as written (its parent stamped)."
  def append_written(dir, hex, entry, event, cipher) do
    {entry, written} = append(Path.join(dir, hex), entry, event, cipher)
    {Loaded.put(dir, hex, entry), written}
  end

  @doc "Log `event` (a state update or the like) in a woken conversation."
  def log_event(dir, hex, event) do
    section(dir, hex, fn dir, cipher, entry ->
      {entry, _} = append(Path.join(dir, hex), entry, event, cipher)
      Loaded.put(dir, hex, entry)
      :ok
    end)

    :ok
  end

  defp record_stats(conv_dir, entry, call, response, info, cipher, save? \\ true) do
    features = Features.for_llm(call.llm)
    stats = entry.state |> Model.get("stats") |> Model.dump(:plaintext)
    usage_id = Object.get(call.llm, "usage_id") || "default"
    registered = Map.get(Map.get(entry, :llm_registry, %{}), usage_id)

    # A call is something the LLM object remembers (see `install_llm/4`):
    # only the one still registered, not one a switch replaced mid-call.
    entry =
      if registered == nil or Lifecycle.py_equal(registered, call.llm),
        do: Map.update(entry, :called_ids, MapSet.new([usage_id]), &MapSet.put(&1, usage_id)),
        else: entry

    # The records name the model of the LLM holding the usage id's session
    # when the call ends (its telemetry follows the latest LLM registered).
    label =
      if registered, do: Object.get(registered, "model"), else: Object.get(call.llm, "model")

    info =
      info
      |> Map.put(:max_input_tokens, Features.get(features, "max_input_tokens"))
      |> Map.put(:label_model, label)

    {entry, stats} =
      if MapSet.member?(Map.get(entry, :unmetered, MapSet.new()), usage_id) do
        # Recorded in the LLM's session, which the stats do not track.
        hidden = Map.get(Map.get(entry, :hidden_metrics, %{}), usage_id)
        usage = if hidden, do: PyJSON.object([{usage_id, hidden}]), else: %Object{}

        recorded =
          PyJSON.object(usage_to_metrics: usage)
          |> Metrics.record(call.llm, response, info)
          |> Object.get("usage_to_metrics")
          |> Object.get(usage_id)

        {Map.update(
           entry,
           :hidden_metrics,
           %{usage_id => recorded},
           &Map.put(&1, usage_id, recorded)
         ), stats}
      else
        {entry, Metrics.record(stats, call.llm, response, info)}
      end

    {:ok, model} = Model.validate("ConversationStats", stats)
    entry = %{entry | state: Model.put(entry.state, "stats", model)}
    entry = if save?, do: save(conv_dir, entry, cipher), else: entry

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
      if held, do: unhold_run(conv_dir)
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
  `LocalConversation.pause`'s `_park_or_lock_state`: while a step of a run
  holds the state lock through its tools, the pause is parked for the
  step to apply when it ends (`:parked`, at once, the status still
  `running`); otherwise `fun` runs under the lock (`{:ok, result}`),
  polling between the two as Python does.
  """
  def park_pause_or_lock(conv_dir, fun) do
    key = Path.expand(conv_dir)

    case GenServer.call(__MODULE__, {:park_pause, key}) do
      :parked ->
        # EventService.pause: no queued run starts after it.
        set_rerun(conv_dir, false)
        :parked

      :not_held ->
        case try_locked(conv_dir, fun) do
          {:ok, result} ->
            {:ok, result}

          :busy ->
            Process.sleep(50)
            park_pause_or_lock(conv_dir, fun)
        end
    end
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

  @doc """
  `LocalConversation.reject_pending_actions` on a woken conversation: a
  step waiting for confirmation is let go (`idle`), then each action
  without a result gets a `UserRejectObservation` with `reason`.
  """
  def reject(dir, hex, cipher, reason) do
    conv_dir = Path.join(dir, hex)

    locked(conv_dir, fn ->
      entry = Loaded.get(dir, hex)
      actions = pending(conv_dir, entry)

      entry =
        if status(entry) == "waiting_for_confirmation",
          do: Lifecycle.set_field(conv_dir, entry, "execution_status", "idle", cipher),
          else: entry

      entry =
        Enum.reduce(actions, entry, fn action, entry ->
          event =
            PyJSON.object(
              id: EventLog.uuid4(),
              timestamp: EventLog.timestamp(),
              source: "environment",
              tool_name: Object.get(action, "tool_name"),
              tool_call_id: Object.get(action, "tool_call_id"),
              rejection_reason: reason,
              rejection_source: "user",
              action_id: Object.get(action, "id"),
              kind: "UserRejectObservation"
            )

          {entry, _} = append(conv_dir, entry, event, cipher)
          entry
        end)

      Loaded.put(dir, hex, entry)
      :ok
    end)
  end

  @doc "`LocalConversation.set_confirmation_policy`: the policy saved, as a state update."
  def set_confirmation_policy(dir, hex, cipher, policy),
    do: set_state_field(dir, hex, cipher, "confirmation_policy", policy)

  @doc "`LocalConversation.set_security_analyzer`: the analyzer (or nil) saved, as a state update."
  def set_security_analyzer(dir, hex, cipher, analyzer),
    do: set_state_field(dir, hex, cipher, "security_analyzer", analyzer)

  defp set_state_field(dir, hex, cipher, field, value) do
    conv_dir = Path.join(dir, hex)

    locked(conv_dir, fn ->
      entry = Loaded.get(dir, hex)
      entry = Lifecycle.set_field(conv_dir, entry, field, value, cipher)
      Loaded.put(dir, hex, entry)
      :ok
    end)
  end

  ## Switching the model (LocalConversation.switch_llm and friends)

  @doc """
  `LocalConversation.switch_llm(llm)` on a woken conversation: `:ok` or
  `{:error, message}` (an ACP agent). `llm` is a validated `LLM` model.

  The registry is the conversation's, in memory (`:llm_registry`): an LLM
  added before the agent was ready (before the registry was subscribed to
  the stats) is never metered in this process (`:unmetered`), as in the SDK.
  """
  def switch_llm(dir, hex, cipher, %Model{} = llm) do
    conv_dir = Path.join(dir, hex)

    locked(conv_dir, fn ->
      entry = Loaded.get(dir, hex)

      with :ok <- not_acp(entry) do
        entry = install_llm(conv_dir, entry, llm, cipher)
        Loaded.put(dir, hex, entry)
        :ok
      end
    end)
  end

  @doc """
  `LocalConversation.switch_profile(name)`: the profile loaded (or the copy
  the registry cached under `profile:<name>` at the first switch), then
  `switch_llm`. `{:error, :not_found}`, `{:error, {:invalid, message}}` or
  `{:error, message}` (an ACP agent).
  """
  def switch_profile(dir, hex, cipher, name, load) do
    conv_dir = Path.join(dir, hex)

    locked(conv_dir, fn ->
      entry = Loaded.get(dir, hex)
      usage_id = "profile:" <> name

      with :ok <- not_acp(entry),
           {:ok, llm} <- cached_or_load(entry, usage_id, load) do
        entry = install_llm(conv_dir, entry, Model.put(llm, "usage_id", usage_id), cipher)
        Loaded.put(dir, hex, entry)
        :ok
      end
    end)
  end

  defp cached_or_load(entry, usage_id, load) do
    case Map.fetch(Map.get(entry, :llm_registry, %{}), usage_id) do
      {:ok, cached} -> Model.validate("LLM", cached)
      :error -> load.()
    end
  end

  @doc """
  `LocalConversation.switch_reasoning_effort(effort)` on a native agent:
  the active LLM's effort set (or cleared with nil) through `switch_llm`.
  `{:error, message}` when the model has no efforts or not this one.
  """
  def switch_reasoning_effort(dir, hex, cipher, effort) do
    conv_dir = Path.join(dir, hex)

    locked(conv_dir, fn ->
      entry = Loaded.get(dir, hex)

      if acp?(entry) do
        {:error, "Not implemented in actor-box yet: ACP reasoning effort"}
      else
        agent_llm = entry.state |> Model.get("agent") |> Model.get("llm")
        router? = agent_llm.name == "RouterLLM"

        route =
          if router?, do: agent_llm |> Model.get("selection") |> Model.get("manual_route_name")

        llm =
          if router? and route != nil,
            do: agent_llm |> Model.get("llms_for_routing") |> Object.get(route),
            else: agent_llm

        available = if llm.name == "RouterLLM", do: [], else: Store.available_efforts(llm)

        cond do
          router? and route == nil ->
            {:error, "Pin a model route before switching reasoning effort."}

          available == [] ->
            {:error, "The current model does not support configurable reasoning effort."}

          effort != nil and effort not in available ->
            {:error,
             "Reasoning effort #{ActorBox.Settings.Validators.py_repr(effort)} is not supported for the current model. Available efforts: #{Enum.join(available, ", ")}"}

          not router? ->
            entry =
              install_llm(conv_dir, entry, Model.put(llm, "reasoning_effort", effort), cipher)

            Loaded.put(dir, hex, entry)
            :ok

          true ->
            # The pinned route's LLM updated inside the router; its registry
            # slot is replaced only when it holds this LLM.
            updated = Model.put(llm, "reasoning_effort", effort)
            id = Model.get(llm, "usage_id") || "default"
            plain = Model.dump(llm, :plaintext)

            entry =
              case Map.fetch(Map.get(entry, :llm_registry, %{}), id) do
                {:ok, registered} ->
                  if Lifecycle.py_equal(registered, plain),
                    do: register_llm(entry, Model.dump(updated, :plaintext)),
                    else: entry

                :error ->
                  register_llm(entry, Model.dump(updated, :plaintext))
              end

            routes = agent_llm |> Model.get("llms_for_routing") |> Object.put(route, updated)

            entry =
              replace_agent_llm(
                conv_dir,
                entry,
                Model.put(agent_llm, "llms_for_routing", routes),
                cipher
              )

            Loaded.put(dir, hex, entry)
            :ok
        end
      end
    end)
  end

  ## The model router (LocalConversation.add_model_router_route and
  ## update_model_router_selection)

  @doc """
  `add_model_router_route(profile_name, route_name=, base_route_name=)`: the
  profile (the registry's `profile:<name>` copy, or `load.()`) added as a
  route; a plain agent LLM is wrapped in a router first, under
  `base_route_name`. `{:ok, status}` (`ActorBox.LLM.Router.status/1`),
  `{:error, :not_found}`, `{:error, {:invalid, message}}` or
  `{:error, message}`.
  """
  def add_router_route(dir, hex, cipher, profile_name, route_name, base_route_name, load) do
    conv_dir = Path.join(dir, hex)

    locked(conv_dir, fn ->
      entry = Loaded.get(dir, hex)
      usage_id = "profile:" <> profile_name

      with :ok <- not_acp(entry),
           {:ok, llm} <- cached_or_load(entry, usage_id, load) do
        llm = Model.put(llm, "usage_id", usage_id)
        route_name = route_name || profile_name

        # _add_model_router_route_llm: a `default` usage id is renamed after
        # a route other than `default`.
        llm =
          if usage_id == "default" and route_name != "default",
            do: Model.put(llm, "usage_id", route_name),
            else: llm

        current = entry.state |> Model.get("agent") |> Model.get("llm")

        router =
          if current.name == "RouterLLM" do
            {:ok, current}
          else
            Model.validate(
              "RouterLLM",
              PyJSON.object(llms_for_routing: PyJSON.object([{base_route_name, current}]))
            )
          end

        with {:ok, router} <- router,
             {:ok, router} <- with_route(router, route_name, llm) do
          entry = replace_agent_llm(conv_dir, entry, router, cipher)
          Loaded.put(dir, hex, entry)
          {:ok, Router.status(Model.dump(router, :plaintext))}
        else
          {:error, {:validation, [error | _]}} -> {:error, error_message(error)}
          other -> other
        end
      end
    end)
  end

  defp with_route(_router, "", _llm), do: {:error, "Model router route_name cannot be empty"}

  defp with_route(router, name, llm) do
    routes = Model.get(router, "llms_for_routing")

    if Object.has_key?(routes, name),
      do: {:error, "Model router route already exists: #{name}"},
      else: {:ok, Model.put(router, "llms_for_routing", Object.put(routes, name, llm))}
  end

  defp error_message(%{msg: "Value error, " <> message}), do: message
  defp error_message(%{msg: message}), do: message

  @doc """
  `update_model_router_selection(selection)`: `{:ok, status}` or
  `{:error, message}` (an ACP agent, no router, an unknown route).
  `selection` is a validated `ModelRouterSelection`.
  """
  def update_router_selection(dir, hex, cipher, %Model{} = selection) do
    conv_dir = Path.join(dir, hex)

    locked(conv_dir, fn ->
      entry = Loaded.get(dir, hex)
      current = entry.state |> Model.get("agent") |> Model.get("llm")
      routes = if current.name == "RouterLLM", do: Model.get(current, "llms_for_routing")
      name = Model.get(selection, "manual_route_name")

      cond do
        acp?(entry) ->
          not_acp(entry)

        current.name != "RouterLLM" ->
          {:error, "Current agent LLM is not a RouterLLM."}

        name != nil and not Object.has_key?(routes, name) ->
          {:error, Router.unknown_route(routes, name)}

        true ->
          router = Model.put(current, "selection", selection)
          entry = replace_agent_llm(conv_dir, entry, router, cipher)
          Loaded.put(dir, hex, entry)
          {:ok, Router.status(Model.dump(router, :plaintext))}
      end
    end)
  end

  @doc """
  `EventService.update_secrets` then `LocalConversation.update_secrets`:
  the sources added to the state's secret registry in place (no state
  update, nothing written until the next change). A launched agent
  profile's `secret_refs` gains the new names (meta.json).
  """
  def update_secrets(dir, hex, cipher, %Object{} = secrets) do
    conv_dir = Path.join(dir, hex)

    locked(conv_dir, fn ->
      entry = Loaded.get(dir, hex)
      registry = Model.get(entry.state, "secret_registry")

      sources =
        Enum.reduce(secrets.pairs, Model.get(registry, "secret_sources"), fn {k, v}, acc ->
          Object.put(acc, k, v)
        end)

      state =
        Model.put(entry.state, "secret_registry", Model.put(registry, "secret_sources", sources))

      entry = %{entry | state: state}
      entry = Lifecycle.add_secret_refs(conv_dir, entry, Object.keys(secrets), cipher)
      Loaded.put(dir, hex, entry)
      :ok
    end)
  end

  @doc """
  `LocalConversation.add_mcp_servers` on a loaded conversation, `servers`
  an `Object` of name to `MCPServer` (decrypted with `cipher` first, as
  the route does): `:ok` or `{:error, message}` (400). A conversation
  whose servers have started starts the new ones before it answers,
  their tools named `{server}_{tool}`; before that they are only
  recorded and start with the others. Once the conversation has events
  the names join the state's `runtime_mcp_servers`, which keeps their
  tools prefixed when it is reopened. `${VAR}` references in the servers
  are not expanded (`expand_mcp_servers` is not ported).
  """
  def add_mcp_servers(dir, hex, cipher, %Object{} = servers) do
    conv_dir = Path.join(dir, hex)

    servers = %Object{
      pairs: for({name, server} <- servers.pairs, do: {name, decrypted(server, cipher)})
    }

    dumps = for {name, server} <- servers.pairs, do: {name, Model.dump(server, :plaintext)}

    sse = Enum.find(dumps, fn {_, dump} -> Object.get(dump, "transport") == "sse" end)

    with :ok <-
           if(acp?(Loaded.get(dir, hex)),
             do: {:error, "Runtime MCP additions require an OpenHands agent"},
             else: :ok
           ),
         :ok <-
           if(sse,
             do: {:error, "Runtime MCP additions do not support SSE transport: #{elem(sse, 0)}"},
             else: :ok
           ),
         {:ok, ready, started} <- locked(conv_dir, fn -> mcp_unclaimed(dir, hex, servers) end),
         {:ok, added} <-
           if(ready,
             do: MCP.Sessions.start_added(hex, dumps, mcp_mask(dir, hex)),
             else: {:ok, nil}
           ) do
      result =
        locked(conv_dir, fn ->
          with {:ok, _, _} <- mcp_unclaimed(dir, hex, servers),
               :ok <-
                 if(added,
                   do:
                     MCP.Sessions.install(
                       hex,
                       added,
                       Object.keys(servers),
                       agent_tool_names(dir, hex),
                       tools_regex(dir, hex)
                     ),
                   else: :ok
                 ) do
            entry = Loaded.get(dir, hex)
            agent = Model.get(entry.state, "agent")
            config = Model.get(agent, "mcp_config") || %Object{}

            config =
              Enum.reduce(servers.pairs, config, fn {k, v}, acc -> Object.put(acc, k, v) end)

            entry =
              Lifecycle.set_field(
                conv_dir,
                entry,
                "agent",
                Model.put(agent, "mcp_config", config),
                cipher
              )

            entry =
              if started do
                current = Model.get(entry.state, "runtime_mcp_servers") || []
                names = current ++ Enum.reject(Object.keys(servers), &(&1 in current))
                Lifecycle.set_field(conv_dir, entry, "runtime_mcp_servers", names, cipher)
              else
                entry
              end

            Loaded.put(dir, hex, entry)
            :ok
          end
        end)

      if result != :ok and added, do: MCP.Sessions.discard(added)
      if result == :ok, do: publish_state(dir, hex)
      result
    end
  end

  # The names of the tools the agent has now (`AgentBase._tools`).
  defp agent_tool_names(dir, hex) do
    entry = Loaded.get(dir, hex)

    case prepare(entry.state, Map.get(entry, :launched, false), Map.get(entry, :tool_profiles)) do
      {:ok, ready} -> Enum.map(ready.tools, & &1.name)
      _ -> []
    end
  end

  defp tools_regex(dir, hex),
    do: Loaded.get(dir, hex).state |> Model.get("agent") |> Model.get("filter_tools_regex")

  defp decrypted(server, nil), do: server

  defp decrypted(server, cipher) do
    {:ok, server} = Model.validate("MCPServer", Model.dump(server, :plaintext), %{cipher: cipher})
    server
  end

  # The names not taken by a server that is running or starting (a
  # configured one whose startup failed can be added again):
  # `{:ok, agent_ready, started}`.
  defp mcp_unclaimed(dir, hex, servers) do
    entry = Loaded.get(dir, hex)
    config = entry.state |> Model.get("agent") |> Model.get("mcp_config")
    configured = if match?(%Object{}, config), do: Object.keys(config), else: []
    running = configured -- MCP.Sessions.failed(hex)

    case Enum.sort(Enum.filter(Object.keys(servers), &(&1 in running))) do
      [] ->
        ready = MCP.Sessions.ready?(hex)
        {:ok, ready, ready or EventLog.read(Path.join(dir, hex)) != []}

      taken ->
        {:error,
         "MCP server already exists: [" <> Enum.map_join(taken, ", ", &("'" <> &1 <> "'")) <> "]"}
    end
  end

  # `_mcp_start_failure_reason`'s masking: the conversation's secret
  # values, then `redact_text_secrets`.
  defp mcp_mask(dir, hex) do
    entry = Loaded.get(dir, hex)

    values =
      SecretRegistry.resolve_uncached(
        Path.expand(Path.join(dir, hex)),
        SecretRegistry.sources(entry.state)
      )

    fn text -> text |> ActorBox.Tools.Terminal.mask(values) |> ActorBox.Redact.text_secrets() end
  end

  @doc "`_model_router_status` of a loaded conversation's agent LLM."
  def router_status(entry),
    do:
      entry.state
      |> Model.get("agent")
      |> Model.get("llm")
      |> Model.dump(:plaintext)
      |> Router.status()

  defp acp?(entry), do: match?(%Model{name: "ACPAgent"}, Model.get(entry.state, "agent"))

  defp not_acp(entry) do
    if acp?(entry),
      do:
        {:error,
         "switch_llm and switch_profile are not supported for ACP conversations; use switch_acp_model instead."},
      else: :ok
  end

  # switch_llm: the registry slot for the LLM's usage id (re)filled, then
  # _replace_agent_llm: the agent's LLM replaced, a condenser that mirrored
  # it following, every LLM of the new agent registered, and the agent set
  # on the state. The SDK sets a new agent object: an update even when the
  # config is the same, once the LLM has made a call (its private state
  # then differs from the copy the condenser holds); otherwise only a
  # changed config is one.
  defp install_llm(conv_dir, entry, %Model{} = llm, cipher) do
    plain = Model.dump(llm, :plaintext)
    id = Object.get(plain, "usage_id") || "default"

    # The registered LLM is reused when its config is the same; otherwise
    # the slot is filled again (LLMRegistry.remove, then add).
    entry =
      case Map.fetch(Map.get(entry, :llm_registry, %{}), id) do
        {:ok, registered} ->
          if Lifecycle.py_equal(registered, plain), do: entry, else: register_llm(entry, plain)

        :error ->
          register_llm(entry, plain)
      end

    replace_agent_llm(conv_dir, entry, llm, cipher)
  end

  # LocalConversation._replace_agent_llm: the agent copied with the LLM
  # (the condenser following it), the agent's new LLMs registered, then set.
  defp replace_agent_llm(conv_dir, entry, %Model{} = llm, cipher) do
    id = Model.get(llm, "usage_id") || "default"
    agent = Model.get(entry.state, "agent")
    current = agent |> Model.get("llm") |> Model.dump(:plaintext)
    {agent, mirrored} = agent |> Model.put("llm", llm) |> mirror_condenser(current, llm)

    entry =
      agent
      |> Model.dump(:plaintext)
      |> llms([])
      |> Enum.reverse()
      |> Enum.reduce(entry, fn other, acc ->
        if Map.has_key?(
             Map.get(acc, :llm_registry, %{}),
             Object.get(other, "usage_id") || "default"
           ),
           do: acc,
           else: register_llm(acc, other)
      end)

    # The condenser gets a new copy of the LLM, sharing its private state.
    # An LLM's first call settles that state: a copy taken before then
    # (`:condenser_source` `{id, false}`, or the condenser's own LLM, nil)
    # differs from one taken after, so the agent differs.
    {force, entry} =
      if mirrored do
        called = MapSet.member?(Map.get(entry, :called_ids, MapSet.new()), id)

        {called and Map.get(entry, :condenser_source) != {id, true},
         Map.put(entry, :condenser_source, {id, called})}
      else
        {false, entry}
      end

    entry = Lifecycle.set_field(conv_dir, entry, "agent", agent, cipher, force: force)

    # The update event holds the agent object, router included: routing
    # later sets `last_selected_route_name` on that router in place, which
    # the loaded log shows (`EventLog.route_chosen/3`). A new router object
    # without an update leaves no event holding it.
    router_event =
      case {llm.name, Map.get(entry, :last_update)} do
        {"RouterLLM", {"agent", id}} -> id
        _ -> nil
      end

    Map.put(entry, :router_event, router_event)
  end

  # LLMRegistry.add, with ConversationStats.register_llm subscribed once the
  # agent is ready: a new usage id starts at zero. Before that, its session
  # records out of sight (`:hidden_metrics`); added again once the agent is
  # ready, the session's counts show.
  defp register_llm(entry, %Object{} = llm) do
    id = Object.get(llm, "usage_id") || "default"
    entry = Map.update(entry, :llm_registry, %{id => llm}, &Map.put(&1, id, llm))

    # A new LLM object: it has made no call, and no copy of it exists yet.
    entry =
      entry
      |> Map.update(:called_ids, MapSet.new(), &MapSet.delete(&1, id))
      |> then(fn e ->
        if match?({^id, _}, Map.get(e, :condenser_source)),
          do: Map.put(e, :condenser_source, nil),
          else: e
      end)

    cond do
      not Map.get(entry, :agent_ready, false) ->
        Map.update(entry, :unmetered, MapSet.new([id]), &MapSet.put(&1, id))

      true ->
        hidden = Map.get(Map.get(entry, :hidden_metrics, %{}), id)

        entry =
          entry
          |> Map.update(:unmetered, MapSet.new(), &MapSet.delete(&1, id))
          |> Map.update(:hidden_metrics, %{}, &Map.delete(&1, id))

        stats = entry.state |> Model.get("stats") |> Model.dump(:plaintext)
        usage = Object.get(stats, "usage_to_metrics") || %Object{}

        if Object.has_key?(usage, id) do
          entry
        else
          usage = Object.put(usage, id, hidden || Metrics.zero(Object.get(llm, "model")))

          {:ok, model} =
            Model.validate("ConversationStats", Object.put(stats, "usage_to_metrics", usage))

          %{entry | state: Model.put(entry.state, "stats", model)}
        end
    end
  end

  # _condenser_for_switched_llm: an LLMSummarizingCondenser (or an
  # AgentResetCondenser's hard condenser) whose LLM had the agent LLM's
  # config (usage id aside) gets the new LLM under its own usage id.
  defp mirror_condenser(agent, current, new_llm) do
    condenser = Model.get(agent, "condenser")

    {summarizer, wrap} =
      case condenser do
        %Model{name: "AgentResetCondenser"} ->
          {Model.get(condenser, "hard_condenser"), &Model.put(condenser, "hard_condenser", &1)}

        other ->
          {other, & &1}
      end

    with %Model{name: "LLMSummarizingCondenser"} <- summarizer,
         own = Model.get(summarizer, "llm"),
         true <-
           Lifecycle.py_equal(
             Object.delete(Model.dump(own, :plaintext), "usage_id"),
             Object.delete(current, "usage_id")
           ) do
      mirrored = Model.put(new_llm, "usage_id", Model.get(own, "usage_id"))
      {Model.put(agent, "condenser", wrap.(Model.put(summarizer, "llm", mirrored))), true}
    else
      _ -> {agent, false}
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
          unhold_run(conv_dir)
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
    ActorBox.Conversations.Goal.drop(conv_dir)
    ActorBox.Inbox.Outcome.drop(conv_dir)

    case runner(conv_dir) do
      nil ->
        :ok

      pid ->
        stop_runner(pid)
        :ets.delete(@table, Path.expand(conv_dir))
        unhold_run(conv_dir)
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
