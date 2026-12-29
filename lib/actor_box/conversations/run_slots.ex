defmodule ActorBox.Conversations.RunSlots do
  @moduledoc """
  The server's run capacity (`max_concurrent_runs`, 10 by default): the
  `asyncio.Semaphore` behind the SDK server's `RunSlot`.

  A slot is held by one or more processes (a create request and the run it
  starts share one, as `RunSlot.share` does) and is returned once every
  holder has released it or exited. A run's process holds its slot for its
  whole life, so a run that re-arms for a message keeps it, as a chained run
  keeps its session permit.
  """

  use GenServer

  alias ActorBox.Config

  @default 10

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "A slot held by `holder`, or `:full`."
  def acquire(holder \\ self()), do: GenServer.call(__MODULE__, {:acquire, holder, limit()})

  @doc "`holder` holds `slot` too."
  def share(slot, holder), do: GenServer.call(__MODULE__, {:share, slot, holder})

  @doc "`holder` lets `slot` go."
  def release(slot, holder \\ self()), do: GenServer.call(__MODULE__, {:release, slot, holder})

  @doc """
  `fun` with a slot held by this process (kept in the process dictionary,
  where a run started meanwhile shares it), then released: `{:ok, result}`,
  or `:full`.
  """
  def with_slot(fun) do
    case acquire() do
      :full ->
        :full

      {:ok, slot} ->
        Process.put(__MODULE__, slot)

        try do
          {:ok, fun.()}
        after
          Process.delete(__MODULE__)
          release(slot)
        end
    end
  end

  @doc "The slot this process holds for a create, if any."
  def current, do: Process.get(__MODULE__)

  @doc """
  The configured capacity: validated when the config is loaded (and by
  `InitRequest`), so only an omitted field takes the default.
  """
  def limit(config \\ Config.current()) do
    case config.extra["max_concurrent_runs"] do
      nil ->
        @default

      n ->
        case ActorBox.Lax.int(n) do
          {:ok, n} when n >= 1 -> n
          _ -> @default
        end
    end
  end

  @doc "The slot `holder` holds, if any (a run starting its successor)."
  def held_by(holder), do: GenServer.call(__MODULE__, {:held_by, holder})

  @impl true
  def init(nil), do: {:ok, %{slots: %{}, monitors: %{}}}

  @impl true
  def handle_call({:acquire, holder, limit}, _from, state) do
    if map_size(state.slots) >= limit do
      {:reply, :full, state}
    else
      slot = make_ref()
      state = put_in(state.slots[slot], MapSet.new())
      {:reply, {:ok, slot}, hold(state, slot, holder)}
    end
  end

  def handle_call({:share, slot, holder}, _from, state) do
    if Map.has_key?(state.slots, slot),
      do: {:reply, :ok, hold(state, slot, holder)},
      else: {:reply, :gone, state}
  end

  def handle_call({:held_by, holder}, _from, state) do
    slot = Enum.find_value(state.monitors, fn {_, {slot, h}} -> if h == holder, do: slot end)
    {:reply, slot, state}
  end

  def handle_call({:release, slot, holder}, _from, state),
    do: {:reply, :ok, let_go(state, slot, holder)}

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _} -> {:noreply, state}
      {{slot, holder}, monitors} -> {:noreply, drop(%{state | monitors: monitors}, slot, holder)}
    end
  end

  defp hold(state, slot, holder) do
    if MapSet.member?(state.slots[slot], holder) do
      state
    else
      ref = Process.monitor(holder)

      %{
        state
        | slots: Map.update!(state.slots, slot, &MapSet.put(&1, holder)),
          monitors: Map.put(state.monitors, ref, {slot, holder})
      }
    end
  end

  defp let_go(state, slot, holder) do
    case Enum.find(state.monitors, fn {_, v} -> v == {slot, holder} end) do
      nil ->
        state

      {ref, _} ->
        Process.demonitor(ref, [:flush])
        drop(%{state | monitors: Map.delete(state.monitors, ref)}, slot, holder)
    end
  end

  defp drop(state, slot, holder) do
    case state.slots[slot] do
      nil ->
        state

      holders ->
        holders = MapSet.delete(holders, holder)

        if MapSet.size(holders) == 0,
          do: %{state | slots: Map.delete(state.slots, slot)},
          else: %{state | slots: Map.put(state.slots, slot, holders)}
    end
  end
end
