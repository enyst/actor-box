defmodule ActorBox.Conversations.LeaseTest do
  use ExUnit.Case, async: false

  alias ActorBox.Conversations.Lease

  setup do
    dir = Path.join(System.tmp_dir!(), "actor-box-lease-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  # Holds are counted: the lease goes with the last.
  test "a lease held twice is released with the second unhold", %{dir: dir} do
    lease = Path.join(dir, "owner_lease.json")
    assert Lease.hold(dir) == :ok
    assert Lease.hold(dir) == :ok
    assert Lease.unhold(dir) == :ok
    assert File.exists?(lease)
    assert Lease.unhold(dir) == :ok
    refute File.exists?(lease)
    refute Lease.held?(dir)
  end

  # A renewal racing the last unhold neither raises nor writes the lease back.
  test "renewals racing the last unhold leave no lease behind", %{dir: dir} do
    for _ <- 1..50 do
      assert Lease.hold(dir) == :ok
      renewers = for _ <- 1..4, do: Task.async(fn -> Lease.renew(dir) end)
      assert Lease.unhold(dir) == :ok
      assert Enum.all?(Task.await_many(renewers), &(&1 == :ok))
      refute File.exists?(Path.join(dir, "owner_lease.json"))
    end
  end
end
