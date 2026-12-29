defmodule ActorBox.Conversations.RunSlotsTest do
  use ExUnit.Case, async: false

  alias ActorBox.Conversations.RunSlots

  # RunSlot: a shared permit goes back once every holder let it go or exited.
  test "a shared slot is returned once all holders are gone" do
    limit = RunSlots.limit()
    holders = for _ <- 1..(limit - 1), do: spawn(fn -> Process.sleep(:infinity) end)
    for pid <- holders, do: assert({:ok, _} = RunSlots.acquire(pid))

    {:ok, slot} = RunSlots.acquire()
    assert RunSlots.acquire(spawn(fn -> Process.sleep(:infinity) end)) == :full

    runner = spawn(fn -> Process.sleep(:infinity) end)
    assert RunSlots.share(slot, runner) == :ok
    RunSlots.release(slot)
    assert RunSlots.acquire(spawn(fn -> Process.sleep(:infinity) end)) == :full

    Process.exit(runner, :kill)
    Process.sleep(50)
    other = spawn(fn -> Process.sleep(:infinity) end)
    assert {:ok, _} = RunSlots.acquire(other)

    for pid <- [other | holders], do: Process.exit(pid, :kill)
  end
end
