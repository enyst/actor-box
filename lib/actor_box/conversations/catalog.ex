defmodule ActorBox.Conversations.Catalog do
  @moduledoc """
  The conversation catalog the Python server keeps in memory
  (`ConversationService._conversation_records` and `_broken_metadata`):
  what the startup scan found, per conversations directory, in scan order.

  The directory is scanned once, on its first use (Python scans when the
  service starts). After that the catalog changes only through this server:
  a conversation created, updated, archived or deleted here (`put/2`,
  `remove/2`). Like Python, a folder another process adds, or its
  `meta.json` changed, is not seen until the next start; changes to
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

  @doc """
  Add or replace the record `id` of `dir` (a created conversation, or new
  metadata), keeping its place in the order; a new id goes last.
  """
  def put(dir, record) do
    Agent.update(__MODULE__, fn state ->
      case state do
        %{^dir => catalog} ->
          order =
            if Map.has_key?(catalog.records, record.id),
              do: catalog.order,
              else: catalog.order ++ [record.id]

          broken = Enum.reject(catalog.broken, &(&1.id == record.id))

          Map.put(state, dir, %{
            catalog
            | order: order,
              records: Map.put(catalog.records, record.id, record),
              broken: broken
          })

        _ ->
          state
      end
    end)
  end

  @doc "Forget the conversation `id` of `dir` (deleted)."
  def remove(dir, id) do
    Agent.update(__MODULE__, fn state ->
      case state do
        %{^dir => catalog} ->
          Map.put(state, dir, %{
            catalog
            | order: List.delete(catalog.order, id),
              records: Map.delete(catalog.records, id),
              broken: Enum.reject(catalog.broken, &(&1.id == id))
          })

        _ ->
          state
      end
    end)
  end

  @doc "Forget every catalog, so the next use scans again (a restart)."
  def reset, do: Agent.update(__MODULE__, fn _ -> %{} end)
end
