defmodule ActorBox.Inbox.Outcome do
  @moduledoc """
  Tag a conversation with how its turns end (`ConversationOutcomeSubscriber`
  and `AttentionService.watch`), while the inbox is on.

  One process per live conversation it follows, started when the
  conversation is loaded with the inbox on (`watch/2`) and for every loaded
  one when the inbox is turned on (`watch_live/0`); it ends with the
  conversation's close (`drop/1`). `ActorBox.Conversations.EventLog`
  hands it each appended event (`observe/2`), in order, and
  `ActorBox.Inbox.Turns` reads the turns from them.

  When a run finishes it tags the conversation with how the agent's last
  message ended (`turn=asking` or `turn=finished`, and `ask`), and, when the
  resolution judge (`ActorBox.Inbox.Judge`) finds nothing left for the
  user, marks it resolved (`resolved=auto` with its note). A turn that
  asked the user something is never resolved automatically; a failed judge
  leaves the turn asking, since nobody read the reply. A new user message
  removes these tags (`asking` stays for another conversation's message).

  Tag writes run one after another in event order, in a worker, so event
  appends are never slowed down; a new turn cancels a judge still reading
  the last one. Every write goes through
  `ActorBox.Conversations.Lifecycle.change_tags/2` (the state lock).

  A project member also tells its coordinator (`ActorBox.Projects.Wake`)
  when a turn ends (after the tags are written), when it stops on the user,
  and when the user writes to it. These notices run in a second worker,
  one after another, so a coordinator's whole step never holds up the tags;
  each checks first that the conversation is still a member.
  """

  use GenServer, restart: :temporary

  require Logger

  alias ActorBox.Conversations.{EventLog, Lifecycle, Loaded}
  alias ActorBox.Inbox
  alias ActorBox.Inbox.{Judge, Turns}
  alias ActorBox.Projects.Wake
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model

  @registry ActorBox.Inbox.Outcomes
  @supervisor ActorBox.Inbox.OutcomeSupervisor
  @auto_resolve_threshold 0.9

  @doc "The registry and the supervisor of the processes, for the application."
  def children,
    do: [
      {Registry, keys: :unique, name: @registry},
      {DynamicSupervisor, name: @supervisor, strategy: :one_for_one}
    ]

  def start_link({dir, hex}),
    do: GenServer.start_link(__MODULE__, {dir, hex}, name: via(Path.join(dir, hex)))

  defp via(conv_dir), do: {:via, Registry, {@registry, Path.expand(conv_dir)}}

  # AttentionService.tracks: the inbox is on, or it is a project's member.
  defp tracked?(dir, hex), do: ActorBox.Projects.tracks?(current(dir, hex))

  @doc "Follow `hex`'s events, if they are tracked and nothing follows them yet."
  def watch(dir, hex) do
    if Process.whereis(@supervisor) && whereis(Path.join(dir, hex)) == nil && tracked?(dir, hex) do
      case DynamicSupervisor.start_child(@supervisor, {__MODULE__, {dir, hex}}) do
        {:ok, _} -> :ok
        {:error, {:already_started, _}} -> :ok
        _ -> :ok
      end
    end

    :ok
  end

  @doc "`watch_live`: follow every loaded conversation (the inbox was turned on)."
  def watch_live, do: Enum.each(Loaded.keys(), fn {dir, hex} -> watch(dir, hex) end)

  @doc "Hand `event`, just appended to `conv_dir`'s log, to its follower."
  def observe(conv_dir, event) do
    case whereis(conv_dir) do
      nil -> :ok
      pid -> send(pid, {:event, event})
    end
  end

  @doc "Stop following `conv_dir` (it closed): its judge and queued writes go."
  def drop(conv_dir) do
    case whereis(conv_dir) do
      nil -> :ok
      pid -> DynamicSupervisor.terminate_child(@supervisor, pid)
    end

    :ok
  end

  @doc false
  def whereis(conv_dir) do
    if Process.whereis(@registry) do
      case Registry.lookup(@registry, Path.expand(conv_dir)) do
        [{pid, _}] -> pid
        [] -> nil
      end
    end
  end

  @doc "Wait until the queued tag writes are done (tests)."
  def drain(conv_dir) do
    case whereis(conv_dir) do
      nil -> :ok
      pid -> GenServer.call(pid, :drain, 120_000)
    end
  end

  ## The process

  @impl true
  def init({dir, hex}) do
    Process.flag(:trap_exit, true)

    {:ok,
     %{
       dir: dir,
       hex: hex,
       tracker: Turns.new(),
       queue: :queue.new(),
       worker: nil,
       notices: :queue.new(),
       notifier: nil,
       judge: nil,
       drains: []
     }}
  end

  @impl true
  def handle_info({:event, event}, state) do
    {signals, tracker} =
      try do
        Turns.observe(state.tracker, event)
      rescue
        error ->
          Logger.warning(
            "Conversation outcome update failed for conversation #{state.hex}: #{Exception.message(error)}"
          )

          {[], state.tracker}
      end

    state = Enum.reduce(signals, %{state | tracker: tracker}, &act/2)
    {:noreply, state}
  end

  def handle_info({:judging, pid}, state), do: {:noreply, %{state | judge: pid}}

  def handle_info({:notify, step}, state), do: {:noreply, notify(state, step)}

  def handle_info({:EXIT, pid, _reason}, %{worker: pid} = state),
    do: {:noreply, next(%{state | worker: nil, judge: nil})}

  def handle_info({:EXIT, pid, _reason}, %{notifier: pid} = state),
    do: {:noreply, next_notice(%{state | notifier: nil})}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def handle_call(:drain, from, state) do
    if idle?(state),
      do: {:reply, :ok, state},
      else: {:noreply, %{state | drains: [from | state.drains]}}
  end

  @impl true
  def terminate(_reason, state) do
    if state.judge, do: Process.exit(state.judge, :kill)
    if state.worker, do: Process.exit(state.worker, :kill)
    if state.notifier, do: Process.exit(state.notifier, :kill)
    :ok
  end

  defp idle?(state),
    do:
      state.worker == nil and :queue.is_empty(state.queue) and state.notifier == nil and
        :queue.is_empty(state.notices)

  defp act({:turn_started, by_user}, state) do
    # The user moved on: the last turn's verdict no longer matters.
    if state.judge, do: Process.exit(state.judge, :kill)
    state = %{state | judge: nil}
    # An outcome still being written is not in the tags yet: the reopen
    # waits behind it.
    pending = state.worker != nil or not :queue.is_empty(state.queue)

    if pending or Enum.any?(Inbox.board_tags(), &Object.has_key?(tags(state), &1)),
      do: enqueue(state, {:reopen, not by_user}),
      else: state
  end

  defp act({:turn_ended, ended}, state),
    do: enqueue(state, {:record, ended, project(state)})

  defp act({:user_wrote, text}, state) do
    case project(state) do
      nil -> state
      project -> notify(state, {:user_wrote, project, text})
    end
  end

  defp act({:turn_stopped, stopped}, state) do
    case project(state) do
      nil -> state
      project -> notify(state, {:stopped, project, stopped})
    end
  end

  defp project(state) do
    case Object.get(tags(state), "project") do
      project when is_binary(project) and project != "" -> project
      _ -> nil
    end
  end

  # The coordinator's news, on a chain of its own: a delivery can wait for
  # the coordinator's whole step, and must not hold up the tags.
  defp notify(state, step), do: next_notice(%{state | notices: :queue.in(step, state.notices)})

  defp next_notice(%{notifier: nil} = state) do
    case :queue.out(state.notices) do
      {{:value, step}, notices} ->
        %{dir: dir, hex: hex} = state

        notifier =
          spawn_link(fn ->
            try do
              if ActorBox.Projects.member_of(current(dir, hex)) != nil,
                do: tell(step, dir, hex)
            rescue
              error ->
                Logger.warning(
                  "Notifying the coordinator about conversation #{hex} failed: #{Exception.message(error)}"
                )
            end
          end)

        %{state | notices: notices, notifier: notifier}

      {:empty, _} ->
        drained(state)
    end
  end

  defp next_notice(state), do: state

  defp drained(state) do
    if idle?(state) do
      Enum.each(state.drains, &GenServer.reply(&1, :ok))
      %{state | drains: []}
    else
      state
    end
  end

  defp tell({:user_wrote, project, text}, _dir, hex),
    do: Wake.relay_user_message(hex, project, text)

  defp tell({:stopped, project, stopped}, dir, hex) do
    Wake.notify_stopped(
      hex,
      project,
      stopped.status,
      stopped.text,
      starter(dir, hex, stopped.sender, stopped.sender_known)
    )
  end

  defp tell({:finished, project, turn, ended}, dir, hex) do
    Wake.notify_finished(
      hex,
      project,
      turn,
      ended.text,
      starter(dir, hex, ended.sender, ended.sender_known)
    )
  end

  # Who started the turn: as seen, or read back from the event log when the
  # tracker did not see it begin (_logged_turn_sender).
  defp starter(_dir, _hex, sender, true), do: sender

  defp starter(dir, hex, _sender, false) do
    dir
    |> Path.join(hex)
    |> EventLog.files()
    |> Enum.reverse()
    |> Stream.map(&event/1)
    |> Enum.find(&start?/1)
    |> case do
      nil -> nil
      start -> Object.get(start, "sender")
    end
  end

  defp enqueue(state, step), do: next(%{state | queue: :queue.in(step, state.queue)})

  defp next(%{worker: nil} = state) do
    case :queue.out(state.queue) do
      {{:value, step}, queue} ->
        server = self()
        %{dir: dir, hex: hex} = state

        worker =
          spawn_link(fn ->
            try do
              run(step, dir, hex, server)
            rescue
              error ->
                Logger.warning(
                  "Conversation outcome tag update failed for conversation #{hex}: #{Exception.message(error)}"
                )
            end
          end)

        %{state | queue: queue, worker: worker}

      {:empty, _} ->
        drained(state)
    end
  end

  defp next(state), do: state

  ## The steps (run in the worker)

  defp run({:reopen, keep_question}, dir, hex, _server) do
    if tracked?(dir, hex) do
      keys = Inbox.board_tags()

      # Another conversation's message does not answer the user's question.
      keys =
        if keep_question and question_open?(current(dir, hex)),
          do: keys -- ["turn", "ask"],
          else: keys

      for key <- Enum.sort(keys), Object.has_key?(current(dir, hex), key) do
        set_tag(hex, key, nil)
      end
    end
  end

  defp run({:record, ended, project}, dir, hex, server) do
    if tracked?(dir, hex), do: record(ended, project, dir, hex, server)
  end

  defp record(ended, project, dir, hex, server) do
    %{turn: turn, ask: ask, text: text} = ended
    tags = current(dir, hex)

    cond do
      question_open?(tags) ->
        # The user has not answered the last question: it stays theirs.
        {turn, ask} =
          if turn != "asking", do: {"asking", Object.get(tags, "ask")}, else: {turn, ask}

        set_turn(dir, hex, turn, ask)
        notify_finished(server, project, turn, ended)

      coordinator?(tags, hex) ->
        # The coordinator's turns show as they ended; nothing judges or
        # resolves the conversation the user steers the project from.
        set_turn(dir, hex, turn, ask)
        notify_finished(server, project, turn, ended)

      true ->
        judge_and_conclude(ended, project, dir, hex, server, tags, turn, ask, text)
    end
  end

  defp notify_finished(_server, nil, _turn, _ended), do: :ok

  defp notify_finished(server, project, turn, ended),
    do: send(server, {:notify, {:finished, project, turn, ended}})

  # ProjectService._is_coordinator.
  defp coordinator?(tags, hex) do
    case ActorBox.Projects.member_of(tags) do
      nil -> false
      project -> Object.get(project, "coordinator_conversation_id") == hex
    end
  end

  defp judge_and_conclude(ended, project, dir, hex, server, tags, turn, ask, text) do
    {verdict, failed, shown} =
      if ended.judged != nil and not Object.has_key?(tags, "resolved") do
        # The board shows the turn finished while the judge reads it.
        set_turn(dir, hex, turn, ask)

        case judge(dir, hex, ended.judged, server) do
          {:ok, verdict} ->
            {verdict, false, true}

          :cancelled ->
            {nil, false, true}

          {:error, message} ->
            Logger.warning("Resolution judge failed for conversation #{hex}: #{message}")
            {nil, true, true}
        end
      else
        {nil, false, false}
      end

    # Stopped being tracked meanwhile: the verdict goes nowhere.
    if not shown or tracked?(dir, hex) do
      conclude(dir, hex, ended, turn, ask, text, verdict, failed, shown, fn turn ->
        notify_finished(server, project, turn, ended)
      end)
    end
  end

  defp conclude(dir, hex, ended, turn, ask, text, verdict, failed, shown, notify) do
    shown_turn = {turn, ask}

    {turn, ask} =
      cond do
        failed -> {"asking", ask || Turns.ask_line(text)}
        verdict != nil and Judge.needs_user?(verdict) -> {"asking", ask || Turns.ask_line(text)}
        verdict != nil -> {"finished", nil}
        true -> {turn, ask}
      end

    if not shown or {turn, ask} != shown_turn, do: set_turn(dir, hex, turn, ask)
    notify.(turn)

    unless turn == "asking" or Object.has_key?(current(dir, hex), "resolved") or
             (verdict != nil and Judge.needs_user?(verdict)) do
      score = ended.score

      note =
        cond do
          verdict != nil and Judge.resolved?(verdict) ->
            Judge.note(verdict)

          verdict == nil and is_number(score) and score >= @auto_resolve_threshold ->
            "#{Judge.two_places(score)} critic"

          true ->
            nil
        end

      if note do
        # Never over the user's own resolve.
        set_tag(hex, "resolved", "auto", only_if_absent: true)

        if Object.get(current(dir, hex), "resolved") == "auto",
          do: set_tag(hex, "resolvenote", note)
      end
    end
  end

  defp set_turn(dir, hex, turn, ask) do
    set_tag(hex, "turn", turn)
    if ask != nil or Object.has_key?(current(dir, hex), "ask"), do: set_tag(hex, "ask", ask)
  end

  # The judge in its own process, which a new turn kills.
  defp judge(dir, hex, judged, server) do
    case Loaded.peek(dir, hex) do
      nil ->
        {:ok, nil}

      entry ->
        llm = entry.state |> Model.get("agent") |> Model.dump(:plaintext) |> Object.get("llm")
        id = entry.state |> Model.get("id") |> to_string()
        worker = self()

        {pid, ref} =
          spawn_monitor(fn ->
            {task, earlier} = context(Path.join(dir, hex))
            state = Map.merge(judged, %{task: task, earlier: earlier})
            send(worker, {:verdict, self(), Judge.judge(llm, id, state)})
          end)

        send(server, {:judging, pid})

        receive do
          {:verdict, ^pid, result} ->
            Process.demonitor(ref, [:flush])
            result

          {:DOWN, ^ref, _, _, :killed} ->
            :cancelled

          {:DOWN, ^ref, _, _, reason} ->
            {:error, inspect(reason)}
        end
    end
  end

  # conversation_context: the first message and the requests between it
  # and the current turn, oldest first. Each scan stops once it has them,
  # as Python's do: the first from the oldest event, the latest six turn
  # starts from the newest.
  defp context(conv_dir) do
    files = EventLog.files(conv_dir)
    task_event = files |> Stream.map(&event/1) |> Enum.find(&start?/1)

    earlier =
      files
      |> Enum.reverse()
      |> Stream.map(&event/1)
      |> Stream.filter(&start?/1)
      |> Enum.take(Judge.earlier_kept() + 1)
      |> Enum.drop(1)
      |> Enum.reverse()
      |> Enum.reject(
        &(task_event != nil and Object.get(&1, "id") == Object.get(task_event, "id"))
      )
      |> Enum.map(&Turns.text/1)
      |> Enum.reject(&(&1 in [nil, ""]))

    earlier = if task_event == nil, do: [], else: earlier
    {if(task_event, do: Turns.text(task_event)), earlier}
  end

  defp event({_idx, _id, path}) do
    with {:ok, raw} <- File.read(path),
         {:ok, %Object{} = event} <- ActorBox.PyJSON.decode(raw) do
      event
    else
      _ -> nil
    end
  end

  defp start?(nil), do: false
  defp start?(event), do: Turns.starts_turn?(event)

  defp question_open?(tags),
    do: Object.get(tags, "turn") == "asking" and not Object.has_key?(tags, "resolved")

  defp current(dir, hex) do
    case Loaded.peek(dir, hex) do
      nil -> %Object{}
      entry -> Model.get(entry.stored, "tags") || %Object{}
    end
  end

  defp tags(state), do: current(state.dir, state.hex)

  # set_conversation_tag: one tag set or removed, the others kept.
  defp set_tag(hex, key, value, opts \\ []) do
    Lifecycle.change_tags(hex, fn current ->
      cond do
        Keyword.get(opts, :only_if_absent, false) and Object.has_key?(current, key) ->
          {:keep, current}

        value == nil and not Object.has_key?(current, key) ->
          {:keep, current}

        value == nil ->
          tags = Object.delete(current, key)
          {:write, tags, tags}

        Object.get(current, key) == value ->
          {:keep, current}

        true ->
          tags = Object.put(current, key, value)
          {:write, tags, tags}
      end
    end)
  end
end
