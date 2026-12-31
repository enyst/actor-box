defmodule ActorBox.Conversations.EventLogWalkTest do
  use ExUnit.Case, async: true

  alias ActorBox.Conversations.EventLog
  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  @moduletag :tmp_dir

  defp event(dir, i, id, parent) do
    pairs = [kind: "MessageEvent", id: id, source: "user"]
    pairs = if parent, do: pairs ++ [parent_id: parent], else: pairs
    name = "event-#{String.pad_leading("#{i}", 5, "0")}-#{id}.json"
    File.write!(Path.join([dir, "events", name]), PyJSON.encode!(PyJSON.object(pairs)))
  end

  setup %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "events"))
    event(dir, 1, "aaaaaaaa-1", nil)
    event(dir, 2, "aaaaaaaa-2", "aaaaaaaa-1")
    event(dir, 3, "aaaaaaaa-3", "__root__")
    event(dir, 4, "aaaaaaaa-4", "aaaaaaaa-gone")
    :ok
  end

  test "the branch from the last real event, newest first", %{tmp_dir: dir} do
    ids = dir |> EventLog.walk_back(nil, false) |> Enum.map(&Object.get(&1, "id"))
    # 4's lost parent chains to 3, whose explicit root ends the branch.
    assert ids == ["aaaaaaaa-4", "aaaaaaaa-3"]

    ids = dir |> EventLog.walk_back("aaaaaaaa-2", false) |> Enum.map(&Object.get(&1, "id"))
    assert ids == ["aaaaaaaa-2", "aaaaaaaa-1"]

    assert dir |> EventLog.walk_back(nil, true) |> Enum.to_list() == []
    assert dir |> EventLog.walk_back("unknown", false) |> Enum.to_list() == []
  end

  test "a walk that stops early reads no older file", %{tmp_dir: dir} do
    # A FIFO with no writer: reading it would block the test.
    [older] = Path.wildcard(Path.join([dir, "events", "event-00002-*.json"]))
    File.rm!(older)
    {_, 0} = System.cmd("mkfifo", [older])

    task =
      Task.async(fn ->
        dir |> EventLog.walk_back("aaaaaaaa-2", false) |> Enum.take(0)
        dir |> EventLog.walk_back(nil, false) |> Enum.take(2) |> Enum.map(&Object.get(&1, "id"))
      end)

    assert Task.await(task, 5_000) == ["aaaaaaaa-4", "aaaaaaaa-3"]
  end
end
