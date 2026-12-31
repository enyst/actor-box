defmodule ActorBox.Conversations.Loaded do
  @moduledoc """
  The conversations this server has loaded: created here, or woken by a
  write (`PATCH`, a writer's `agent_final_response`, `DELETE`). Python
  keeps each in an `EventService` with its `ConversationState` in memory
  until it is archived, deleted, or idle for `conversation_idle_ttl_seconds`
  (20 minutes by default, and never while a socket is subscribed to it or
  a run is going),
  swept every max(60, ttl / 2) seconds; so does actor-box, without a
  runtime.

  What lives in memory matters on disk: the state's secrets keep their
  values (a key redacted in `base_state.json` is unset only after a restart)
  and the conversation's request secrets join its secret registry, so the
  next save of the state writes them. A reader's `agent_final_response`
  answers only for a loaded conversation, as Python's does.

  An entry is `%{stored:, state:, signature:, touched:}`; `signature` is
  the `base_state.json` this server last wrote or read. If the file has
  changed since (another server took the conversation over), the entry is
  stale and the state is read again.
  """

  use GenServer

  alias ActorBox.Config
  alias ActorBox.Conversations.{EventLog, Store, Subscribers}

  @default_idle_ttl 1200

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The live entry of `id` in `dir`, or nil (unknown, idle too long, or changed on disk)."
  def get(dir, id) do
    case GenServer.call(__MODULE__, {:get, {dir, id}}) do
      nil ->
        nil

      entry ->
        conv_dir = Path.join(dir, id)

        live =
          Subscribers.any?(conv_dir) or ActorBox.Conversations.Run.running?(conv_dir) or
            ActorBox.Conversations.Goal.active?(conv_dir) or
            not idle?(entry, idle_ttl(), now())

        ours = Store.state_signature(Path.join(conv_dir, "base_state.json")) == entry.signature

        cond do
          live and ours ->
            %{entry | stored: EventLog.with_activity(conv_dir, entry.stored)}

          # Idle past the TTL, met before the sweep: closed as the sweep
          # closes it (its activity saved). Or another server wrote the
          # state since: the activity this one has not saved yet is still
          # saved, onto that server's metadata, before letting go.
          true ->
            activity = EventLog.activity(conv_dir)
            GenServer.call(__MODULE__, {:drop, {dir, id}})
            # Closed as the sweep closes it: its MCP servers and judges go.
            ActorBox.MCP.Sessions.close(id)
            ActorBox.Conversations.Goal.drop(conv_dir)
            ActorBox.Inbox.Outcome.drop(conv_dir)
            save_activity(dir, id, activity)
            nil
        end
    end
  end

  @doc "Keep `entry` (its `touched` set to now)."
  def put(dir, id, entry) do
    # Its lease held while it is loaded (taken under the write that loads it).
    EventLog.hold(Path.join(dir, id))
    entry = Map.put(entry, :touched, now())
    fresh = GenServer.call(__MODULE__, {:put, {dir, id}, entry})
    # A conversation going live: the inbox follows it (AttentionService.watch).
    if fresh, do: ActorBox.Inbox.Outcome.watch(dir, id)
    entry
  end

  @doc "The entry of `id` in `dir` as it is held, or nil; no access counted, nothing closed."
  def peek(dir, id), do: GenServer.call(__MODULE__, {:get, {dir, id}})

  @doc "The `{dir, id}` of every loaded conversation."
  def keys, do: GenServer.call(__MODULE__, :keys)

  @doc """
  Count an access to `id` as activity (`EventService.touch`), without
  reading or replacing the entry; whether it is held.
  """
  def touch(dir, id), do: GenServer.call(__MODULE__, {:touch, {dir, id}, now()})

  @doc "Forget `id` (closed: archived, deleted or evicted). Returns nil."
  def drop(dir, id) do
    GenServer.call(__MODULE__, {:drop, {dir, id}})
    ActorBox.Inbox.Outcome.drop(Path.join(dir, id))
    EventLog.release_hold(Path.join(dir, id))
    nil
  end

  @doc "Forget everything (a restart)."
  def reset, do: GenServer.call(__MODULE__, :reset)

  @doc "Close every loaded conversation, as a server stopping does, then forget them."
  def shutdown do
    for {dir, id, activity} <- GenServer.call(__MODULE__, :shutdown),
        do: save_activity(dir, id, activity)

    :ok
  end

  @doc "Run one idle sweep now (tests)."
  def sweep, do: GenServer.call(__MODULE__, :sweep)

  @doc "Whether `id` of `dir` is held in memory, without touching or checking it."
  def loaded?(dir, id), do: GenServer.call(__MODULE__, {:get, {dir, id}}) != nil

  @impl true
  def init(nil) do
    # terminate/2 closes the loaded conversations when the server stops.
    Process.flag(:trap_exit, true)
    ActorBox.Conversations.EventLog.init_cache()
    schedule()
    schedule_renewal()
    {:ok, %{}}
  end

  @impl true
  def handle_call({:get, key}, _from, state), do: {:reply, Map.get(state, key), state}

  def handle_call({:put, key, entry}, _from, state),
    do: {:reply, not Map.has_key?(state, key), Map.put(state, key, entry)}

  def handle_call(:keys, _from, state), do: {:reply, Map.keys(state), state}

  def handle_call({:drop, {dir, id} = key}, _from, state) do
    ActorBox.Conversations.EventLog.forget(Path.join(dir, id))
    {:reply, :ok, Map.delete(state, key)}
  end

  def handle_call({:touch, key, now}, _from, state) do
    case state do
      %{^key => entry} -> {:reply, true, Map.put(state, key, %{entry | touched: now})}
      _ -> {:reply, false, state}
    end
  end

  def handle_call(:shutdown, _from, state) do
    {:reply, closing(state), %{}}
  end

  def handle_call(:reset, _from, _state) do
    ActorBox.Conversations.EventLog.forget(:all)
    {:reply, :ok, %{}}
  end

  def handle_call(:sweep, _from, state), do: {:reply, :ok, evict(state)}

  # ConversationService._evict_idle_conversations_loop: every
  # max(60, ttl / 2) seconds, conversations idle for the TTL are closed,
  # whether or not anything asks for them.
  @impl true
  def handle_info(:sweep, state) do
    schedule()
    {:noreply, evict(state)}
  end

  # EventService's lease renewal (every LEASE_RENEW_INTERVAL_SECONDS): the
  # leases held for unsaved activity, renewed in their own process, since
  # a renewal takes the lease file's lock. A lease lost meanwhile (another
  # server took the conversation over) is no longer held.
  def handle_info(:renew, state) do
    schedule_renewal()

    Task.start(fn ->
      for conv_dir <- EventLog.held() do
        if ActorBox.Conversations.Lease.renew(conv_dir) == :lost,
          do: EventLog.release_hold(conv_dir)
      end
    end)

    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp evict(state) do
    ttl = idle_ttl()
    now = now()

    {gone, kept} =
      Map.split_with(state, fn {{dir, id}, entry} ->
        idle?(entry, ttl, now) and not Subscribers.any?(Path.join(dir, id)) and
          not ActorBox.Conversations.Run.running?(Path.join(dir, id)) and
          not ActorBox.Conversations.Goal.active?(Path.join(dir, id))
      end)

    # Saved in their own processes: a save takes the state lock, whose
    # holders call this server.
    for {dir, id, activity} <- closing(gone),
        do: Task.start(fn -> save_activity(dir, id, activity) end)

    kept
  end

  @impl true
  def terminate(_reason, state) do
    for {dir, id, activity} <- closing(state), do: save_activity(dir, id, activity)
    :ok
  end

  # EventService.__aexit__: the activity `updated_at` still in memory
  # saved to meta.json, then the service is gone. Each closing
  # conversation's unsaved activity time, taken now (its cache forgotten).
  defp closing(entries) do
    for {{dir, id}, _entry} <- entries do
      conv_dir = Path.join(dir, id)
      activity = EventLog.activity(conv_dir)
      EventLog.forget(conv_dir)
      # The conversation's close: its MCP servers stop (a reopen starts them
      # again, which also makes its agent ready again).
      ActorBox.MCP.Sessions.close(id)
      ActorBox.Conversations.Goal.drop(conv_dir)
      ActorBox.Inbox.Outcome.drop(conv_dir)
      {dir, id, activity}
    end
  end

  # Only that time, and only if it is the later one, onto meta.json as it is
  # then (another server may have renamed or retagged it since), under the
  # state lock and the lease as every metadata write is: a lease another
  # live server holds keeps it, as Python's write guard refuses a save once
  # the conversation is no longer its own.
  # The lease held for the activity is given back after the save. A
  # conversation deleted meanwhile is not recreated (`Lease.with_lease`
  # refuses a missing folder).
  defp save_activity(dir, id, nil), do: EventLog.release_hold(Path.join(dir, id))

  defp save_activity(dir, id, activity) do
    conv_dir = Path.join(dir, id)

    ActorBox.Conversations.Run.locked(conv_dir, fn ->
      ActorBox.Conversations.Lease.with_lease(conv_dir, fn ->
        ActorBox.Conversations.Lifecycle.save_activity(dir, id, activity)
      end)
    end)

    EventLog.release_hold(conv_dir)
  end

  # `conversation_idle_ttl_seconds: null` keeps conversations loaded.
  defp idle?(_entry, nil, _now), do: false
  defp idle?(entry, ttl, now), do: now - entry.touched >= ttl * 1000

  defp schedule do
    interval =
      Application.get_env(:actor_box, :loaded_sweep_ms) ||
        round(max(60.0, (idle_ttl() || 0) / 2) * 1000)

    Process.send_after(self(), :sweep, interval)
  end

  defp schedule_renewal do
    ttl = ActorBox.Conversations.Lease.ttl()
    interval = if ttl > 0, do: max(round(ttl * 1000 / 3), 1000), else: 15_000
    Process.send_after(self(), :renew, interval)
  end

  defp now, do: System.monotonic_time(:millisecond)

  # The TTL in seconds, or nil when the config sets it to null (Python then
  # starts no eviction task); an omitted value is the 20-minute default.
  defp idle_ttl do
    case Map.fetch(Config.current().extra, "conversation_idle_ttl_seconds") do
      {:ok, nil} -> nil
      {:ok, n} when is_number(n) and n > 0 -> n
      _ -> @default_idle_ttl
    end
  end
end
