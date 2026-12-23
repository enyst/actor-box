defmodule ActorBox.FileLock do
  @moduledoc """
  The `filelock.FileLock` the SDK's profile and provider-connection stores
  hold around every read and write: the lock file is created on first use
  (mode 0644, as filelock creates it) and left in place, and callers that
  lock the same path inside this BEAM run one at a time (`:global.trans/4`).

  Like `ActorBox.Settings.Store`, it takes no `flock`, so it does not
  exclude another process writing the same directory; the Python stores'
  30-second lock timeout (`Profile store is busy. Please retry.`, 503)
  therefore never happens here.
  """

  @doc "Run `fun` holding the lock at `path` (its directory must exist)."
  def with_lock(path, fun) do
    touch(path)
    :global.trans({{__MODULE__, Path.expand(path)}, self()}, fun, [node()], :infinity)
  end

  defp touch(path) do
    unless File.exists?(path) do
      case File.open(path, [:write, :exclusive]) do
        {:ok, io} ->
          File.close(io)
          File.chmod(path, 0o644)

        _ ->
          :ok
      end
    end

    :ok
  end

  @doc """
  Write `bytes` to `path` as the SDK's stores do: a
  `tempfile.NamedTemporaryFile` (`tmp<random>.tmp`, mode 0600) in the same
  directory, then `Path.replace` onto `path`.
  """
  def atomic_write(path, bytes) do
    tmp =
      Path.join(
        Path.dirname(path),
        "tmp" <>
          Base.encode32(:crypto.strong_rand_bytes(5), case: :lower, padding: false) <> ".tmp"
      )

    result =
      with {:ok, io} <- File.open(tmp, [:write, :exclusive, :binary]),
           :ok <- File.chmod(tmp, 0o600),
           :ok <- IO.binwrite(io, bytes),
           :ok <- File.close(io) do
        File.rename(tmp, path)
      end

    if result != :ok, do: File.rm(tmp)
    result
  end
end
