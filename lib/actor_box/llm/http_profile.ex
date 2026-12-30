defmodule ActorBox.LLM.HTTPProfile do
  @moduledoc """
  Owns the LLM calls' `:httpc` profile, so the profile and every connection
  it holds live and end with the application.

  A kept-alive connection takes a new call only while it is idle
  (`max_keep_alive_length: 0`): by default httpc queues a call behind one
  still waiting for its answer on the same host, so a slow call (a held
  judge, a long completion) would hold up every other conversation's call
  to that provider.
  """
  use GenServer

  @profile :actor_box_llm

  def profile, do: @profile

  @doc "Lists a call that is out (its caller and owner), so a stop cancels it."
  def out(ref, caller, owner), do: :ets.insert(__MODULE__, {ref, caller, owner})

  @doc "Unlists a call that ended."
  def ended(ref) do
    :ets.delete(__MODULE__, ref)
  rescue
    # The profile stopped (and its table with it) meanwhile.
    ArgumentError -> true
  end

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    Process.flag(:trap_exit, true)
    :ets.new(__MODULE__, [:named_table, :public, :set])
    :ok = Application.ensure_started(:inets)
    # One left by an earlier run of the application (killed before its
    # `terminate/2`) goes with its connections.
    _ = :inets.stop(:httpc, @profile)
    {:ok, _} = :inets.start(:httpc, profile: @profile)
    :ok = :httpc.set_options([max_keep_alive_length: 0, max_sessions: 64], @profile)
    {:ok, nil}
  end

  @impl true
  def terminate(_reason, _state) do
    # httpc's connection handlers outlive a stopped profile; the calls out
    # are cancelled first, which closes theirs.
    # The caller is told (as an error answer, which ends its wait), and the
    # call's owner retires.
    for {ref, caller, owner} <- :ets.tab2list(__MODULE__) do
      :httpc.cancel_request(ref, @profile)
      send(caller, {:http, {ref, {:error, :shutdown}}})
      send(owner, :done)
    end

    _ = :inets.stop(:httpc, @profile)
    :ok
  end
end
