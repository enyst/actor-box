defmodule ActorBox.Conversations.StateLock do
  @moduledoc """
  The conversation state lock, first come first served, as the SDK's
  `FIFOLock` is: a process waiting for it gets it before the holder can
  take it again. A run's step releases it between its tool batch and the
  next LLM call; a socket's snapshot or a message waiting then goes
  first, instead of after the whole run.

  `acquire/1` blocks until the lock is granted; `try_acquire/1` takes it
  only if it is free. A holder or waiter that exits is dropped, so a
  crashed holder frees the lock. Re-entrancy is up to the caller
  (`ActorBox.Conversations.Run.locked/2`).
  """
  use GenServer

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc "Wait for `key`'s lock, then hold it."
  def acquire(key), do: GenServer.call(__MODULE__, {:acquire, key}, :infinity)

  @doc "Take `key`'s lock if it is free: `true`, or `false`."
  def try_acquire(key), do: GenServer.call(__MODULE__, {:try_acquire, key})

  @doc "Release `key`'s lock, which the calling process holds."
  def release(key), do: GenServer.call(__MODULE__, {:release, key})

  @impl true
  def init(:ok), do: {:ok, %{}}

  # state: key => {holder pid, holder monitor, :queue of {from, monitor}}

  @impl true
  def handle_call({:acquire, key}, {pid, _} = from, state) do
    case Map.fetch(state, key) do
      :error ->
        {:reply, :ok, Map.put(state, key, {pid, Process.monitor(pid), :queue.new()})}

      {:ok, {holder, ref, waiters}} ->
        waiter = {from, Process.monitor(pid)}
        {:noreply, Map.put(state, key, {holder, ref, :queue.in(waiter, waiters)})}
    end
  end

  def handle_call({:try_acquire, key}, {pid, _}, state) do
    if Map.has_key?(state, key),
      do: {:reply, false, state},
      else: {:reply, true, Map.put(state, key, {pid, Process.monitor(pid), :queue.new()})}
  end

  def handle_call({:release, key}, {pid, _}, state) do
    case Map.fetch(state, key) do
      {:ok, {^pid, ref, waiters}} ->
        Process.demonitor(ref, [:flush])
        {:reply, :ok, grant(state, key, waiters)}

      _ ->
        {:reply, :ok, state}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    state =
      Enum.reduce(state, state, fn {key, {holder, holder_ref, waiters}}, state ->
        if holder_ref == ref do
          grant(state, key, waiters)
        else
          kept = :queue.filter(fn {_from, waiter_ref} -> waiter_ref != ref end, waiters)
          Map.put(state, key, {holder, holder_ref, kept})
        end
      end)

    {:noreply, state}
  end

  # The next waiter in arrival order holds the lock, or it is free.
  defp grant(state, key, waiters) do
    case :queue.out(waiters) do
      {:empty, _} ->
        Map.delete(state, key)

      {{:value, {{pid, _} = from, ref}}, rest} ->
        GenServer.reply(from, :ok)
        Map.put(state, key, {pid, ref, rest})
    end
  end
end
