defmodule ActorBox.Conversations.Loaded do
  @moduledoc """
  The conversations this server has loaded: created here, or woken by a
  write (`PATCH`, a writer's `agent_final_response`, `DELETE`). Python
  keeps each in an `EventService` with its `ConversationState` in memory
  until it is archived, deleted, or idle for `conversation_idle_ttl_seconds`
  (20 minutes by default); so does actor-box, without a runtime.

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

  use Agent

  alias ActorBox.Config
  alias ActorBox.Conversations.Store

  @default_idle_ttl 1200

  def start_link(_opts), do: Agent.start_link(fn -> %{} end, name: __MODULE__)

  @doc "The live entry of `id` in `dir`, or nil (unknown, idle too long, or changed on disk)."
  def get(dir, id) do
    case Agent.get(__MODULE__, &Map.get(&1, {dir, id})) do
      nil ->
        nil

      entry ->
        fresh =
          now() - entry.touched <= idle_ttl() * 1000 and
            Store.state_signature(Path.join([dir, id, "base_state.json"])) == entry.signature

        if fresh, do: entry, else: drop(dir, id)
    end
  end

  @doc "Keep `entry` (its `touched` set to now)."
  def put(dir, id, entry) do
    entry = Map.put(entry, :touched, now())
    Agent.update(__MODULE__, &Map.put(&1, {dir, id}, entry))
    entry
  end

  @doc "Forget `id` (closed: archived, deleted or evicted). Returns nil."
  def drop(dir, id) do
    Agent.update(__MODULE__, &Map.delete(&1, {dir, id}))
    nil
  end

  @doc "Forget everything (a restart)."
  def reset, do: Agent.update(__MODULE__, fn _ -> %{} end)

  defp now, do: System.monotonic_time(:millisecond)

  defp idle_ttl do
    case Config.current().extra["conversation_idle_ttl_seconds"] do
      n when is_number(n) and n > 0 -> n
      _ -> @default_idle_ttl
    end
  end
end
