defmodule ActorBox.Tools.Terminal.Sessions do
  @moduledoc """
  The conversations' terminals: each conversation's pane pool (its tmux
  server and the state of its panes), and the server-wide tmux setup the
  agent server's lifespan does.

  - At start (`api_lifespan`): `TMUX_TMPDIR` defaults to a per-server
    directory (`$TMPDIR/openhands-agent-server-<os pid>`, or under `/tmp`
    when a socket path there would be too long for `sun_path`), then stale
    sockets are reclaimed (`_cleanup_stale_tmux_sessions`): the legacy
    `openhands` socket always, an `openhands-<32 hex>` socket when nothing
    listens on it or the process recorded as its owner is gone.
  - At stop: every pool's tmux server is killed, `TMUX_TMPDIR` restored,
    and the directory removed if this server made it.
  """

  use GenServer

  require Logger

  alias ActorBox.Tools.Terminal.Tmux

  @table __MODULE__
  @max_socket_path 107
  @socket_name_length byte_size("openhands-") + 32

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "A conversation's executor state, or nil."
  def get(key) do
    case :ets.lookup(@table, {:executor, key}) do
      [{_, executor}] -> executor
      [] -> nil
    end
  end

  @doc "Store a conversation's executor state."
  def put(key, executor) do
    :ets.insert(@table, {{:executor, key}, executor})
    :ok
  end

  @doc "Record a conversation's tmux server, to be killed at stop."
  def register(key, socket) do
    :ets.insert(@table, {{:socket, key}, socket})
    :ok
  end

  @doc "Close a conversation's terminal: its tmux server killed, its state dropped."
  def close(key) do
    case :ets.lookup(@table, {:socket, key}) do
      [{_, socket}] -> Tmux.kill_server(socket)
      [] -> :ok
    end

    :ets.delete(@table, {:socket, key})
    :ets.delete(@table, {:executor, key})
    :ok
  end

  @doc "Close every conversation's terminal."
  def close_all do
    for {{:socket, key}, _socket} <- :ets.tab2list(@table), do: close(key)
    :ok
  end

  @impl true
  def init(nil) do
    Process.flag(:trap_exit, true)
    :ets.new(@table, [:named_table, :public, :set])
    original = System.get_env("TMUX_TMPDIR")
    {dir, defaulted, created} = ensure_tmux_tmpdir(original)

    if Tmux.available?() do
      try do
        cleanup_stale()
      rescue
        error -> Logger.warning("tmux socket cleanup failed: #{Exception.message(error)}")
      end
    end

    {:ok, %{original: original, dir: dir, defaulted: defaulted, created: created}}
  end

  @impl true
  def handle_info({:EXIT, _port, _reason}, state), do: {:noreply, state}
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    for {{:socket, _key}, socket} <- :ets.tab2list(@table), do: Tmux.kill_server(socket)

    if state.defaulted and System.get_env("TMUX_TMPDIR") == state.dir do
      if state.original,
        do: System.put_env("TMUX_TMPDIR", state.original),
        else: System.delete_env("TMUX_TMPDIR")
    end

    if state.created, do: File.rm_rf(state.dir)
    :ok
  end

  ## TMUX_TMPDIR

  defp ensure_tmux_tmpdir(existing) do
    if existing not in [nil, ""] and fits?(existing) do
      {existing, false, false}
    else
      name = "openhands-agent-server-#{System.pid()}"
      default = Path.join(tmp_dir(), name)
      dir = if fits?(default), do: default, else: Path.join("/tmp", name)
      created = not File.exists?(dir)
      File.mkdir_p!(dir)
      System.put_env("TMUX_TMPDIR", dir)
      {dir, true, created}
    end
  end

  # tempfile.gettempdir(): TMPDIR, TEMP, TMP, then /tmp.
  defp tmp_dir do
    Enum.find_value(~w(TMPDIR TEMP TMP), "/tmp", fn name ->
      case System.get_env(name) do
        dir when dir not in [nil, ""] -> if File.dir?(dir), do: Path.expand(dir)
        _ -> nil
      end
    end)
  end

  defp fits?(dir) do
    real =
      case System.cmd("realpath", ["-m", dir], stderr_to_stdout: true) do
        {out, 0} -> String.trim(out)
        _ -> Path.expand(dir)
      end

    byte_size(Path.join(real, "tmux-#{Tmux.uid()}")) + 1 + @socket_name_length <=
      @max_socket_path
  end

  ## Stale sockets

  defp cleanup_stale do
    dir = Tmux.socket_dir()
    File.mkdir_p!(dir)
    _ = File.chmod(dir, 0o700)

    ActorBox.FileLock.with_lock(Path.join(dir, ".openhands-socket-creation.lock"), fn ->
      legacy = Path.join(dir, "openhands")
      if File.exists?(legacy), do: Tmux.kill_server({:name, "openhands"})
      _ = File.rm(legacy)

      for name <- File.ls!(dir), Regex.match?(~r/\Aopenhands-[0-9a-f]{32}\z/, name) do
        path = Path.join(dir, name)

        cond do
          not socket?(path) ->
            :ok

          not listening?(path) ->
            _ = File.rm(path)

          owner_alive?(name) ->
            :ok

          true ->
            Tmux.kill_server({:name, name})
            _ = File.rm(path)
        end
      end
    end)
  end

  defp socket?(path), do: match?({:ok, %File.Stat{type: :other}}, File.lstat(path))

  defp listening?(path) do
    case :gen_tcp.connect({:local, path}, 0, [:local, active: false], 500) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        true

      {:error, reason} when reason in [:enoent, :econnrefused, :econnaborted] ->
        false

      {:error, _} ->
        true
    end
  end

  defp owner_alive?(name) do
    case Tmux.cmd({:name, name}, ["show-options", "-gv", "@openhands_socket_owner_pid"]) do
      {:ok, [pid | _]} ->
        case Integer.parse(String.trim(pid)) do
          {n, ""} when n > 0 -> File.exists?("/proc/#{n}") or pid_alive?(n)
          _ -> false
        end

      _ ->
        false
    end
  end

  defp pid_alive?(n) do
    match?({_, 0}, System.cmd("kill", ["-0", Integer.to_string(n)], stderr_to_stdout: true))
  end
end
