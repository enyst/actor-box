defmodule ActorBox.FileLock do
  @moduledoc """
  The `filelock.FileLock` the SDK's profile, agent-profile and
  provider-connection stores hold around every read and write, and the
  meta-profile store around saves and deletes only: an
  exclusive `flock(2)` on a lock file next to the data (`.profiles.lock`,
  `.agent-profiles.lock`, `.meta-profiles.lock`,
  `.provider-connections.lock`), waited for up to 30 seconds. A wait that
  runs out raises `ActorBox.FileLock.Busy` with the store's `LockTimeout`
  message, which the router answers as Python's domain-error handler does
  (503, `{"detail": "Internal Server Error", "exception": "503: <message>"}`).

  ## Why a `flock` process

  The BEAM has no `flock` (`:file` exposes no advisory locks) and a NIF
  would be a new native dependency. The lock is instead held by util-linux
  `flock(1)`, run as a port:

      flock --exclusive --wait <seconds> --conflict-exit-code 75 <lock file> \\
        /bin/sh -c 'echo locked; read -r line'

  `flock` opens the lock file and takes `flock(LOCK_EX)` on it, the same
  call on the same file `filelock.UnixFileLock` makes, so it excludes and
  is excluded by a Python process (an SDK store, a second server or the
  harness's own `flock`) exactly as two Python processes exclude each
  other. Once it holds the lock, the shell prints `locked` and blocks
  reading its stdin, the port. Releasing writes a newline: the shell exits,
  then `flock`, and the lock is gone before `with_lock/3` returns. If the
  holding Erlang process dies, its port closes, the shell reads end of
  file and the lock is released the same way; if the whole VM dies, the
  pipe closes all the same.

  Waiting is `flock`'s own `--wait` (a blocking `flock` under an interval
  timer) where `filelock` polls a non-blocking attempt every 50 ms; both
  see the lock the moment it is free and give up after the same timeout.
  The wait happens in the calling request process, inside `receive`, so
  nothing global is held and other requests are not delayed. A caller that
  dies while waiting leaves `flock` to finish its wait: if it then gets the
  lock, the shell's `echo` meets a closed pipe and exits at once.

  Each acquisition is its own open file description, so two request
  processes inside this VM exclude each other too, as two threads of the
  Python server do (each thread has its own `FileLock` context). Within a
  process the lock is re-entrant, counted per lock file, as `FileLock` is
  within a thread: the stores nest it (an agent-profile save checks LLM
  profile references under both locks, `save` calls `list`).

  The lock file is created on first use with mode `0o666` less the umask
  (`0644` under the usual `022`), as `filelock` creates it, and left in
  place on release. A lock file that cannot be opened read-write raises
  `ActorBox.FileLock.OpenError` with Python's `OSError` text.

  Where `flock` is not on `PATH` (it ships with util-linux; macOS and
  minimal images may lack it), callers that lock the same path inside this
  VM run one at a time (`:global.trans/4`) with no timeout, and another
  process is not excluded.

  The timeout is Python's constant 30 seconds. Tests may shorten it with
  `Application.put_env(:actor_box, :file_lock_timeout_ms, ms)`; nothing
  else sets it.
  """

  require Logger

  defmodule Busy do
    @moduledoc "A store lock wait ran out (`openhands.sdk.errors.LockTimeout`, 503)."
    defexception [:message, :path]
  end

  defmodule OpenError do
    @moduledoc "The lock file could not be opened (Python's `OSError`, an unhandled 500)."
    defexception [:message, :path, :reason]
  end

  @timeout_ms 30_000
  @conflict 75
  @marker "locked\n"

  @doc """
  Run `fun` holding the lock at `path` (its directory must exist).

  Options: `:busy`, the message of the `Busy` raised when the wait runs
  out (default Python's `Profile store is busy. Please retry.`), `:log`,
  the logged line's prefix (`"[Profile Store] Failed to acquire lock within"`),
  and `wait: :infinity` for a lock taken as a bare `fcntl.flock(LOCK_EX)`
  takes it, with no timeout (the settings and secrets stores' `_file_lock`).
  """
  def with_lock(path, fun, opts \\ []) do
    path = Path.expand(path)
    key = {__MODULE__, path}

    case Process.get(key) do
      depth when is_integer(depth) and depth > 0 ->
        Process.put(key, depth + 1)

        try do
          fun.()
        after
          Process.put(key, depth)
        end

      _ ->
        create(path)

        case flock() do
          nil ->
            :global.trans({key, self()}, fn -> held(key, fun) end, [node()], :infinity)

          flock ->
            port = acquire(flock, path, opts)

            try do
              held(key, fun)
            after
              release(port)
            end
        end
    end
  end

  defp held(key, fun) do
    Process.put(key, 1)

    try do
      fun.()
    after
      Process.delete(key)
    end
  end

  @doc "The lock timeout in milliseconds (Python's 30 seconds)."
  def timeout_ms, do: Application.get_env(:actor_box, :file_lock_timeout_ms, @timeout_ms)

  @doc "The `flock` executable this VM locks with, or `nil` (in-VM locking only)."
  def flock do
    case :persistent_term.get({__MODULE__, :flock}, :unset) do
      :unset ->
        found = System.find_executable("flock")
        :persistent_term.put({__MODULE__, :flock}, found)
        found

      found ->
        found
    end
  end

  # FileLock opens O_RDWR | O_CREAT with mode 0o666 (the umask applies).
  defp create(path) do
    case File.open(path, [:read, :write]) do
      {:ok, io} ->
        File.close(io)

      {:error, reason} ->
        raise OpenError,
          message: ActorBox.PyErrors.os_error(reason, repr(path)),
          path: path,
          reason: reason
    end
  end

  defp acquire(flock, path, opts) do
    infinite? = Keyword.get(opts, :wait) == :infinity
    timeout = if infinite?, do: :infinity, else: timeout_ms()

    wait =
      if infinite?,
        do: [],
        else: ["--wait", :erlang.float_to_binary(timeout / 1000, decimals: 3)]

    port =
      Port.open({:spawn_executable, flock}, [
        :binary,
        :exit_status,
        :use_stdio,
        :stderr_to_stdout,
        :hide,
        args:
          ["--exclusive"] ++
            wait ++
            [
              "--conflict-exit-code",
              Integer.to_string(@conflict),
              path,
              "/bin/sh",
              "-c",
              "echo locked; read -r line"
            ]
      ])

    grace = if infinite?, do: :infinity, else: timeout + 5_000

    case await(port, "", grace) do
      :locked ->
        port

      :timeout ->
        secs = py_float(timeout / 1000)
        prefix = Keyword.get(opts, :log, "[Profile Store] Failed to acquire lock within")
        Logger.error("#{prefix} #{secs}s")

        raise Busy,
          message: Keyword.get(opts, :busy, "Profile store is busy. Please retry."),
          path: path

      {:error, output} ->
        raise OpenError,
          message: "flock failed on #{repr(path)}: #{String.trim(output)}",
          path: path,
          reason: :flock
    end
  end

  defp await(port, buffer, grace) do
    receive do
      {^port, {:data, data}} ->
        buffer = buffer <> data
        if String.contains?(buffer, @marker), do: :locked, else: await(port, buffer, grace)

      {^port, {:exit_status, @conflict}} ->
        :timeout

      {^port, {:exit_status, _status}} ->
        {:error, buffer}
    after
      grace ->
        close(port)
        :timeout
    end
  end

  # The shell reads the newline and exits, then flock: the lock is free
  # when this returns.
  defp release(port) do
    try do
      Port.command(port, "\n")
    rescue
      ArgumentError -> :ok
    end

    receive do
      {^port, {:exit_status, _}} -> :ok
    after
      5_000 -> close(port)
    end

    flush(port)
  end

  defp close(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp flush(port) do
    receive do
      {^port, _} -> flush(port)
    after
      0 -> :ok
    end
  end

  # repr(float) for the timeouts used here.
  defp py_float(value) when value == trunc(value), do: "#{trunc(value)}.0"
  defp py_float(value), do: Float.to_string(value)

  @doc """
  Write `bytes` to `path` as the SDK's stores do: a
  `tempfile.NamedTemporaryFile` (`tmp<random>.tmp`, mode 0600) in the same
  directory, then `Path.replace` onto `path`.
  """
  def atomic_write(path, bytes) do
    case write_replace(path, bytes) do
      :ok -> :ok
      {:error, reason, _message} -> {:error, reason}
    end
  end

  @doc """
  `atomic_write/2`, failing as Python's `OSError` reads: `{:error, reason,
  str(error)}`, naming the temporary file (or `'tmp' -> 'path'` when the
  replace fails).
  """
  def write_replace(path, bytes) do
    tmp =
      Path.join(
        Path.dirname(path),
        "tmp" <>
          Base.encode32(:crypto.strong_rand_bytes(5), case: :lower, padding: false) <> ".tmp"
      )

    result =
      with {:open, {:ok, io}} <- {:open, File.open(tmp, [:write, :exclusive, :binary])},
           {:open, :ok} <- {:open, File.chmod(tmp, 0o600)},
           {:open, :ok} <- {:open, IO.binwrite(io, bytes)},
           {:open, :ok} <- {:open, File.close(io)},
           {:replace, :ok} <- {:replace, File.rename(tmp, path)} do
        :ok
      else
        {:open, {:error, reason}} ->
          {:error, reason, ActorBox.PyErrors.os_error(reason, repr(tmp))}

        {:replace, {:error, reason}} ->
          {:error, reason, ActorBox.PyErrors.os_error(reason, repr(tmp) <> " -> " <> repr(path))}
      end

    if result != :ok, do: File.rm(tmp)
    result
  end

  defp repr(path), do: ActorBox.Settings.Validators.py_repr(path)
end
