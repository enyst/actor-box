defmodule ActorBox.Conversations.StateLockTest do
  use ExUnit.Case, async: true

  alias ActorBox.Conversations.StateLock

  defp key, do: {__MODULE__, make_ref()}

  defp waiter(key, test, tag) do
    spawn(fn ->
      :ok = StateLock.acquire(key)
      send(test, {:got, tag})
      receive do: (:release -> StateLock.release(key))
    end)
  end

  test "waiters get the lock in arrival order, before the holder takes it again" do
    key = key()
    test = self()
    :ok = StateLock.acquire(key)

    a = waiter(key, test, :a)
    Process.sleep(20)
    b = waiter(key, test, :b)
    Process.sleep(20)

    :ok = StateLock.release(key)
    # The holder asks again at once; the waiters were first.
    again = Task.async(fn -> StateLock.acquire(key) && send(test, {:got, :holder}) end)

    assert_receive {:got, :a}
    send(a, :release)
    assert_receive {:got, :b}
    refute_received {:got, :holder}
    send(b, :release)
    assert_receive {:got, :holder}
    Task.await(again)
  end

  test "try_acquire takes only a free lock" do
    key = key()
    assert StateLock.try_acquire(key)
    task = Task.async(fn -> StateLock.try_acquire(key) end)
    refute Task.await(task)
    :ok = StateLock.release(key)
  end

  test "a holder that exits frees the lock; a waiter that exits is skipped" do
    key = key()
    test = self()

    holder =
      spawn(fn ->
        :ok = StateLock.acquire(key)
        send(test, :held)
        receive do: (:never -> :ok)
      end)

    assert_receive :held
    gone = waiter(key, test, :gone)
    Process.sleep(20)
    kept = waiter(key, test, :kept)
    Process.sleep(20)
    Process.exit(gone, :kill)
    Process.exit(holder, :kill)

    assert_receive {:got, :kept}
    refute_received {:got, :gone}
    send(kept, :release)
  end
end
