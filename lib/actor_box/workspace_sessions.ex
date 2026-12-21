defmodule ActorBox.WorkspaceSessions do
  @moduledoc """
  Short-lived browser sessions for the workspace file routes, as the Python
  server's `WorkspaceSessionStore`.

  Browsers cannot attach a credential header to `<iframe src>` or
  `<img src>`, so a caller that already holds a credential exchanges it
  (`POST /api/auth/workspace-session`) for a random token carried in an
  HttpOnly cookie. The token is only a lookup key: it is not derived from
  the credential, and only the workspace file routes honor it.

  A session lasts an hour, or until the minting token's `exp` if that comes
  first, and lives as long as the process: a restart drops every session.
  Only SHA-256 digests of tokens are held. At most 10,000 sessions are kept;
  minting past that drops the oldest.
  """
  use GenServer

  alias ActorBox.Auth.Principal

  @ttl 60 * 60
  @limit 10_000

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  Mint a session for `principal`: `{token, expires_at}`, the time in unix
  seconds (a float).
  """
  @spec create(%Principal{}, GenServer.server()) :: {String.t(), float()}
  def create(%Principal{} = principal, server \\ __MODULE__),
    do: GenServer.call(server, {:create, principal})

  @doc "The principal that minted `token`, or nil if it is unknown or expired."
  @spec lookup(String.t() | nil, GenServer.server()) :: %Principal{} | nil
  def lookup(token, server \\ __MODULE__)
  def lookup(token, _server) when token in [nil, ""], do: nil
  def lookup(token, server), do: GenServer.call(server, {:lookup, token})

  @doc "`max(0, round(expires_at - now))`, with Python's round-half-even."
  def max_age(expires_at), do: max(0, round_half_even(expires_at - now()))

  @doc false
  def now, do: System.os_time(:microsecond) / 1_000_000

  defp round_half_even(x) do
    floor = Float.floor(x)
    diff = x - floor

    cond do
      diff > 0.5 -> trunc(floor) + 1
      diff < 0.5 -> trunc(floor)
      rem(trunc(floor), 2) == 0 -> trunc(floor)
      true -> trunc(floor) + 1
    end
  end

  @impl true
  def init(opts) do
    {:ok,
     %{
       sessions: %{},
       order: :queue.new(),
       ttl: Keyword.get(opts, :ttl, @ttl),
       limit: Keyword.get(opts, :limit, @limit)
     }}
  end

  @impl true
  def handle_call({:create, principal}, _from, state) do
    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    now = now()
    expires_at = now + state.ttl

    expires_at =
      if principal.expires_at, do: min(expires_at, principal.expires_at * 1.0), else: expires_at

    state = state |> prune(now) |> make_room()
    digest = digest(token)

    state = %{
      state
      | sessions: Map.put(state.sessions, digest, {principal, expires_at}),
        order: :queue.in(digest, state.order)
    }

    {:reply, {token, expires_at}, state}
  end

  def handle_call({:lookup, token}, _from, state) do
    digest = digest(token)

    case Map.fetch(state.sessions, digest) do
      {:ok, {principal, expires_at}} ->
        if expires_at <= now(),
          do: {:reply, nil, drop(state, digest)},
          else: {:reply, principal, state}

      :error ->
        {:reply, nil, state}
    end
  end

  defp digest(token), do: :crypto.hash(:sha256, token)

  defp drop(state, digest) do
    %{
      state
      | sessions: Map.delete(state.sessions, digest),
        order: :queue.delete(digest, state.order)
    }
  end

  defp prune(state, now) do
    expired = for {digest, {_, at}} <- state.sessions, at <= now, do: digest
    Enum.reduce(expired, state, &drop(&2, &1))
  end

  # Python drops the oldest (first inserted) while at the limit.
  defp make_room(state) do
    if map_size(state.sessions) >= state.limit do
      {{:value, oldest}, order} = :queue.out(state.order)
      make_room(%{state | sessions: Map.delete(state.sessions, oldest), order: order})
    else
      state
    end
  end
end
