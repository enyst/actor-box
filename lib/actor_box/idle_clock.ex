defmodule ActorBox.IdleClock do
  @moduledoc """
  When the server last did work for a client: `/server_info`'s `idle_time`
  counts from it, as Python's `update_last_execution_time()` does. Starts at
  boot; an atomic, so marking it from any process is cheap.
  """

  @key {__MODULE__, :ref}

  @doc "Starts the clock at now (application start)."
  def boot do
    ref = :atomics.new(1, signed: true)
    :persistent_term.put(@key, ref)
    mark()
  end

  @doc "Records activity now. Always `:ok`, so it fits a `with` chain."
  def mark do
    :atomics.put(:persistent_term.get(@key), 1, System.monotonic_time(:millisecond))
    :ok
  end

  @doc "Whole seconds since the last activity, as Python's `int(now - last)`."
  def idle_seconds do
    div(System.monotonic_time(:millisecond) - :atomics.get(:persistent_term.get(@key), 1), 1000)
  end
end
