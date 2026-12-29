defmodule ActorBox.Conversations.Lease do
  @moduledoc """
  The Python server's `ConversationLease` (`conversation_lease.py`): which
  server instance owns a conversation folder, in `owner_lease.json`, read
  and written under an exclusive `flock` on `.owner_lease.lock`.

  A lease names its owner (an instance id, random per VM, as Python's
  `uuid4().hex` per service), a generation (kept on renewal, one more on a
  takeover) and an expiry (`time.time()` plus the TTL). Another owner's
  unexpired lease is held unless its process is known dead: same host and
  the pid gone, a zombie, or a different process start time
  (`/proc/<pid>/stat` field 22).

  Python holds the lease while a conversation is loaded and renews it;
  so does actor-box (`hold/1` when `Loaded` takes the conversation, renewed
  every third of the TTL, `unhold/1` when it is closed), and a run holds
  it too for as long as it lasts (renewed by the run). Holds are counted:
  the lease is released with the last. A write claims it around itself and
  leaves a held lease held. The TTL is `lease_ttl_seconds`
  (default 45; 0 turns leasing off).
  """

  alias ActorBox.{Config, FileLock, PyJSON}
  alias ActorBox.PyJSON.Object

  @file_name "owner_lease.json"
  @lock_name ".owner_lease.lock"
  @default_ttl 45.0

  @doc "This VM's owner instance id (32 hex digits)."
  def instance_id do
    case :persistent_term.get({__MODULE__, :instance}, nil) do
      nil ->
        id = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
        :persistent_term.put({__MODULE__, :instance}, id)
        id

      id ->
        id
    end
  end

  @doc "The lease TTL in seconds (`lease_ttl_seconds`)."
  def ttl(config \\ Config.current()) do
    case config.extra["lease_ttl_seconds"] do
      n when is_number(n) -> n * 1.0
      _ -> @default_ttl
    end
  end

  @doc """
  Run `fun` owning the lease of `conv_dir`: `{:ok, fun.()}`, or `:held` when
  another live owner has it or the folder is gone. The lease is released
  after `fun`, unless leasing is off or it is held.
  """
  def with_lease(conv_dir, fun) do
    key = {__MODULE__, :claimed, Path.expand(conv_dir)}

    cond do
      ttl() <= 0 ->
        {:ok, fun.()}

      # Already this process's (a write inside a write): kept, not released
      # under the outer one.
      Process.get(key) ->
        {:ok, fun.()}

      true ->
        case claim(conv_dir) do
          {:ok, generation} ->
            Process.put(key, true)

            try do
              {:ok, fun.()}
            after
              Process.delete(key)
              release(conv_dir, generation)
            end

          :held ->
            :held
        end
    end
  end

  @doc """
  `claim()`: `{:ok, generation}` or `:held`. A missing folder counts as
  held: claiming does not recreate a conversation another server deleted.
  """
  def claim(conv_dir) do
    if File.dir?(conv_dir), do: claim_present(conv_dir), else: :held
  rescue
    # Deleted between the check and the lock file's open.
    _ in ActorBox.FileLock.OpenError -> :held
  end

  defp claim_present(conv_dir) do
    me = instance_id()

    locked(conv_dir, fn ->
      now = now()

      generation =
        case read(conv_dir) do
          nil ->
            1

          payload ->
            same = payload.owner == me

            cond do
              not same and payload.expires_at > now and not owner_dead?(payload) -> :held
              same -> payload.generation
              true -> payload.generation + 1
            end
        end

      case generation do
        :held ->
          :held

        generation ->
          write(conv_dir, generation, now + ttl())
          {:ok, generation}
      end
    end)
  end

  @doc """
  Hold the lease of `conv_dir` until `unhold/1`: `:ok`, or `:held` when
  another live owner has it. Writes meanwhile renew it but do not release it.
  """
  def hold(conv_dir) do
    if ttl() <= 0 do
      :ok
    else
      serialized(conv_dir, fn ->
        case :persistent_term.get(held_key(conv_dir), nil) do
          # Held already (loaded, or a run): one more holder, released with the last.
          {generation, holders} ->
            :persistent_term.put(held_key(conv_dir), {generation, holders + 1})
            :ok

          nil ->
            case claim(conv_dir) do
              {:ok, generation} ->
                :persistent_term.put(held_key(conv_dir), {generation, 1})
                :ok

              :held ->
                :held
            end
        end
      end)
    end
  end

  @doc "Renew a held lease (a new expiry); `:ok`, or `:lost` when another server took it."
  def renew(conv_dir) do
    if ttl() > 0 do
      serialized(conv_dir, fn ->
        case :persistent_term.get(held_key(conv_dir), nil) do
          # Given back meanwhile: nothing to renew.
          nil ->
            :ok

          {_, holders} ->
            case claim(conv_dir) do
              {:ok, generation} ->
                :persistent_term.put(held_key(conv_dir), {generation, holders})
                :ok

              :held ->
                :persistent_term.erase(held_key(conv_dir))
                :lost
            end
        end
      end)
    else
      :ok
    end
  end

  @doc "Give back a lease taken with `hold/1`."
  def unhold(conv_dir) do
    serialized(conv_dir, fn ->
      case :persistent_term.get(held_key(conv_dir), nil) do
        nil ->
          :ok

        {generation, 1} ->
          :persistent_term.erase(held_key(conv_dir))
          release(conv_dir, generation)

        {generation, holders} ->
          :persistent_term.put(held_key(conv_dir), {generation, holders - 1})
          :ok
      end
    end)
  end

  # Holding, renewing and giving back a held lease, one at a time per
  # conversation (a renewal never meets a hold half given back), under the
  # lease file's lock, which claim and release take again (it is
  # reentrant). A folder gone meanwhile has no lock file to take.
  defp serialized(conv_dir, fun) do
    if File.dir?(conv_dir), do: locked(conv_dir, fun), else: fun.()
  rescue
    _ in ActorBox.FileLock.OpenError -> fun.()
  end

  @doc "Whether this VM holds the lease of `conv_dir` for a run."
  def held?(conv_dir), do: :persistent_term.get(held_key(conv_dir), nil) != nil

  defp held_key(conv_dir), do: {__MODULE__, :held, Path.expand(conv_dir)}

  @doc "`release(generation)`: remove the lease if this instance still owns it."
  def release(conv_dir, generation) do
    if File.dir?(conv_dir) and not held?(conv_dir) do
      locked(conv_dir, fn ->
        case read(conv_dir) do
          %{owner: owner, generation: ^generation} ->
            if owner == instance_id(), do: File.rm(Path.join(conv_dir, @file_name))

          _ ->
            :ok
        end
      end)
    end

    :ok
  end

  defp locked(conv_dir, fun),
    do: FileLock.with_lock(Path.join(conv_dir, @lock_name), fun, wait: :infinity)

  defp now, do: System.os_time(:microsecond) / 1_000_000

  defp read(conv_dir) do
    with {:ok, raw} <- File.read(Path.join(conv_dir, @file_name)),
         {:ok, %Object{} = data} <- PyJSON.decode(raw),
         owner when is_binary(owner) <- Object.get(data, "owner_instance_id"),
         generation when is_integer(generation) <- Object.get(data, "generation"),
         expires when is_number(expires) <- Object.get(data, "expires_at") do
      %{
        owner: owner,
        generation: generation,
        expires_at: expires * 1.0,
        host: Object.get(data, "owner_host"),
        pid: Object.get(data, "owner_pid"),
        started_at: Object.get(data, "owner_started_at")
      }
    else
      _ -> nil
    end
  end

  defp write(conv_dir, generation, expires_at) do
    pid = System.pid() |> String.to_integer()

    pairs = [
      owner_instance_id: instance_id(),
      generation: generation,
      expires_at: expires_at,
      owner_host: host(),
      owner_pid: pid
    ]

    pairs =
      case proc_stat(pid) do
        {_state, started} -> pairs ++ [owner_started_at: started]
        nil -> pairs
      end

    # json.dumps with its default separators.
    text = pairs |> PyJSON.object() |> PyJSON.encode_spaced!()
    path = Path.join(conv_dir, @file_name)
    tmp = Path.join(conv_dir, "owner_lease.tmp")
    File.write!(tmp, text)
    File.rename!(tmp, path)
  end

  defp host do
    case :inet.gethostname() do
      {:ok, name} -> to_string(name)
      _ -> ""
    end
  end

  defp owner_dead?(%{host: host, pid: pid} = payload)
       when is_binary(host) and host != "" and is_integer(pid) do
    cond do
      host != host() -> false
      not alive?(pid) -> true
      true -> stale_start?(payload.started_at, pid)
    end
  end

  defp owner_dead?(_), do: false

  defp stale_start?(recorded, pid) when is_binary(recorded) do
    case proc_stat(pid) do
      {_, current} -> current != recorded
      nil -> false
    end
  end

  defp stale_start?(_, _), do: false

  defp alive?(pid) when pid <= 0, do: false

  defp alive?(pid) do
    case proc_stat(pid) do
      {state, _} when state in ["Z", "X"] ->
        false

      _ ->
        case System.cmd("kill", ["-0", Integer.to_string(pid)], stderr_to_stdout: true) do
          {_, 0} -> true
          {out, _} -> not String.contains?(out, "No such process")
        end
    end
  rescue
    _ -> true
  end

  # (state, start time) from /proc/<pid>/stat, or nil.
  defp proc_stat(pid) do
    with {:ok, stat} <- File.read("/proc/#{pid}/stat"),
         [_, rest] <- last_split(stat),
         fields = String.split(rest),
         true <- length(fields) >= 20 do
      {Enum.at(fields, 0), Enum.at(fields, 19)}
    else
      _ -> nil
    end
  end

  # Split after the last ")" (the command name may hold parentheses).
  defp last_split(stat) do
    case :binary.matches(stat, ")") do
      [] ->
        nil

      matches ->
        {pos, _} = List.last(matches)
        [binary_part(stat, 0, pos), binary_part(stat, pos + 1, byte_size(stat) - pos - 1)]
    end
  end
end
