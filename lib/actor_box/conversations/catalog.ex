defmodule ActorBox.Conversations.Catalog do
  @moduledoc """
  The conversation catalog the Python server keeps in memory
  (`ConversationService._conversation_records` and `_broken_metadata`):
  what the startup scan found, per conversations directory, in scan order.

  The directory is scanned once, on its first use (Python scans when the
  service starts; actor-box has no conversation that could be created in
  between, so the answers are the same). Like Python, later changes to a
  folder's `meta.json` are not seen until the next start; changes to
  `base_state.json` are, by its signature (mtime, size and a digest of
  its bytes, since Erlang's mtime has no nanoseconds): a status filter
  re-reads the status of changed states, and a composed `ConversationInfo`
  is cached until its state changes.

  Records are read and written here; the composing work runs in the
  caller's process.
  """

  use Agent

  alias ActorBox.Conversations.Store

  def start_link(_opts), do: Agent.start_link(fn -> %{} end, name: __MODULE__)

  @doc """
  The catalog of `dir`: `%{order: [id], records: %{id => record}, broken:
  [entry]}`, scanning the directory on first use.
  """
  def get(dir, cipher) do
    case Agent.get(__MODULE__, &Map.get(&1, dir)) do
      nil ->
        {records, broken} = Store.scan(dir, cipher)

        catalog = %{
          order: Enum.map(records, & &1.id),
          records: Map.new(records, &{&1.id, &1}),
          broken: broken
        }

        Agent.get_and_update(__MODULE__, fn state ->
          case Map.fetch(state, dir) do
            {:ok, existing} -> {existing, state}
            :error -> {catalog, Map.put(state, dir, catalog)}
          end
        end)

      catalog ->
        catalog
    end
  end

  @doc "Apply `fun` to the record `id` of `dir`, if it is still there."
  def update(dir, id, fun) do
    Agent.update(__MODULE__, fn state ->
      case state do
        %{^dir => %{records: %{^id => record}} = catalog} ->
          Map.put(state, dir, put_in(catalog.records[id], fun.(record)))

        _ ->
          state
      end
    end)
  end

  @doc "Forget every catalog, so the next use scans again (a restart)."
  def reset, do: Agent.update(__MODULE__, fn _ -> %{} end)
end
