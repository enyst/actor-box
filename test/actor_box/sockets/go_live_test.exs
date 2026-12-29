defmodule ActorBox.Sockets.GoLiveTest do
  use ExUnit.Case, async: true

  alias ActorBox.PyJSON
  alias ActorBox.Sockets.ConversationSocket

  defp state(status, timestamp),
    do:
      PyJSON.object(
        id: "s-#{status}",
        timestamp: timestamp,
        source: "environment",
        key: "full_state",
        value: PyJSON.object(execution_status: status),
        kind: "ConversationStateUpdateEvent"
      )

  defp durable(seq), do: PyJSON.object(id: "e-#{seq}", timestamp: "2026-12-29T07:00:00.000001")

  defp types(frames) do
    Enum.map(frames, fn text ->
      {:ok, frame} = PyJSON.decode(text)
      event = PyJSON.Object.get(frame, "event")

      case PyJSON.Object.get(frame, "type") do
        "transient" -> PyJSON.Object.get(PyJSON.Object.get(event, "value"), "execution_status")
        "durable" -> PyJSON.Object.get(frame, "seq")
        other -> other
      end
    end)
  end

  # _order_around_snapshot: an event older than the snapshot goes before
  # it, a newer one after (a logged one by its index, a transient one by
  # its timestamp), each group in arrival order.
  test "buffered events land around the snapshot as Python orders them" do
    snapshot = state("running", "2026-12-29T07:00:05.000000")

    frames = [
      PyJSON.encode!(PyJSON.object(type: "sync", from_seq: 2, through_seq: 4)),
      PyJSON.encode!(PyJSON.object(type: "transient", event: snapshot))
    ]

    sub = %{
      kind: :session,
      reader: false,
      mark: 4,
      through: 4,
      snapshot_time: "2026-12-29T07:00:05.000000"
    }

    before = [
      {4, durable(4)},
      {nil, state("idle", "2026-12-29T07:00:04.000000")},
      {nil, state("paused", "2026-12-29T07:00:06.000000")},
      {5, durable(5)},
      {nil, state("finished", "2026-12-29T07:00:05.000000")}
    ]

    # Arrived after the snapshot was taken: kept after it, in order, even
    # at the snapshot's own instant.
    later = [{nil, state("stuck", "2026-12-29T07:00:05.000000")}, {6, durable(6)}]

    # seq 4 is replayed already (the mark); the paused state and seq 5 are
    # newer than the snapshot; idle, and finished at the same instant, older.
    assert types(ConversationSocket.go_live(frames, sub, {before, later})) ==
             ["sync", "idle", "finished", "running", "paused", 5, "stuck", 6]
  end
end
