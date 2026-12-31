defmodule ActorBox.VSCode do
  @moduledoc """
  The VS Code server (`VSCodeService`): Coder's code-server behind the
  agent server's authenticating adapter (`priv/code_server_proxy.cjs`, the
  Python server's own script), started with the server when
  `enable_vscode` is on (the default) and stopped with it.

  It starts only when `$CODE_SERVER_ROOT/bin/code-server` exists (root
  `/openhands/.code-server` by default) and `vscode_port` (8001) is free
  on localhost. The adapter runs as `$CODE_SERVER_ROOT/lib/node`, in a
  process group of its own (it runs node as a child), with the server's
  sanitized environment, and reads its config (root, port, a fresh
  connection token, `vscode_base_path`) as JSON on stdin; it is ready when
  it says "OpenHands editor ready" (30 s at most). A failed start leaves
  VS Code off, as in Python.

  Stopping sends SIGTERM to the group, waits up to 5 s for it to exit and
  release the port, then SIGKILL.
  """
  # Room at shutdown for the 5 s grace period, then SIGKILL and its exit.
  use GenServer, shutdown: 15_000

  require Logger

  alias ActorBox.Config
  alias ActorBox.Tools.Terminal.Env

  defmodule StartFailed do
    @moduledoc false
    defexception [:state, message: "code-server exited or timed out before startup"]
  end

  @startup_ms 30_000
  @stop_ms 5_000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Whether VS Code is enabled in the configuration."
  def enabled?(config \\ Config.current()), do: config.extra["enable_vscode"] != false

  @doc "Whether the server is running."
  def running?, do: GenServer.call(__MODULE__, :running?, @startup_ms + 5_000)

  @doc """
  `get_vscode_url`: the URL with the connection token and folder, or nil
  when the server is not running.
  """
  def url(base_url, workspace_dir),
    do: GenServer.call(__MODULE__, {:url, base_url, workspace_dir}, @startup_ms + 5_000)

  @doc "Stop the server and start it again from the current configuration (tests)."
  def restart, do: GenServer.call(__MODULE__, :restart, @startup_ms + @stop_ms + 10_000)

  @impl true
  def init(nil) do
    Process.flag(:trap_exit, true)
    {:ok, idle(), {:continue, :start}}
  end

  @impl true
  def handle_continue(:start, state), do: {:noreply, start(state)}

  @impl true
  def handle_call(:running?, _from, state), do: {:reply, alive?(state), state}

  def handle_call({:url, base_url, workspace_dir}, _from, state),
    do: {:reply, build_url(state, base_url, workspace_dir), state}

  def handle_call(:restart, _from, state) do
    stop(state)
    {:reply, :ok, start(idle())}
  end

  @impl true
  # The server's output, drained; its exit leaves VS Code off.
  def handle_info({port, {:data, _}}, %{port: port} = state), do: {:noreply, state}

  # The group is kept: node's children may outlive the adapter, and a
  # stop still signals them and waits for the port.
  def handle_info({port, {:exit_status, _}}, %{port: port} = state),
    do: {:noreply, %{state | exited: true}}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state), do: stop(state)

  # The `:vscode_startup_ms` setting shortens the wait (tests).
  defp startup_ms, do: Application.get_env(:actor_box, :vscode_startup_ms, @startup_ms)

  defp idle,
    do: %{port: nil, os_pid: nil, token: nil, tcp_port: nil, base_path: nil, exited: false}

  defp alive?(%{port: nil}), do: false
  defp alive?(%{exited: true}), do: false
  defp alive?(%{port: port}), do: Port.info(port) != nil

  defp start(state) do
    config = Config.current()

    if enabled?(config) do
      tcp_port = config.extra["vscode_port"] || 8001
      base_path = config.extra["vscode_base_path"]
      state = %{state | tcp_port: tcp_port, base_path: base_path}

      try do
        launch(state)
      rescue
        error ->
          Logger.error("Failed to start VSCode server: #{Exception.message(error)}")
          stop(state)
          %{idle() | tcp_port: tcp_port, base_path: base_path}
      end
    else
      Logger.info("VSCode is disabled in configuration")
      idle()
    end
  end

  defp launch(state) do
    root = root()

    cond do
      not File.regular?(Path.join([root, "bin", "code-server"])) ->
        Logger.warning("VSCode server binary not found, VSCode will be disabled")
        state

      not port_free?(state.tcp_port) ->
        Logger.warning("Port #{state.tcp_port} is not available, VSCode will be disabled")
        state

      true ->
        token = Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)
        state = %{state | token: token}
        spawn_adapter(state, root)
    end
  end

  defp spawn_adapter(state, root) do
    config =
      JSON.encode!(%{
        "root" => root,
        "port" => state.tcp_port,
        "token" => state.token,
        "basePath" => state.base_path
      })

    # The adapter reads its config to the end of stdin: given from a file
    # only this user can read, removed once the adapter is up.
    dir = Path.join(System.tmp_dir!(), "actor-box-vscode-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    input = Path.join(dir, "config.json")
    File.write!(input, config)
    File.chmod!(input, 0o600)

    try do
      port =
        Port.open({:spawn_executable, "/bin/sh"}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          {:line, 8192},
          args: [
            "-c",
            # A session (and group) of its own; its leader names itself,
            # since setsid forks when it cannot lead in place, then execs
            # the adapter (`-w`: setsid's exit is the adapter's).
            ~s(exec setsid -w sh -c 'echo "openhands-pgid $$"; exec "$0" "$1" < "$2"' "$0" "$1" "$2"),
            Path.join([root, "lib", "node"]),
            proxy_script(),
            input
          ],
          env: environment()
        ])

      state = %{state | port: port}

      # A start that fails once the adapter is spawned stops what it
      # spawned (the group, once the adapter named it).
      ready =
        try do
          {:ok, await_ready(state, System.monotonic_time(:millisecond) + startup_ms())}
        rescue
          error in StartFailed -> {:error, %{error | state: nil}, error.state}
          error -> {:error, error, state}
        end

      case ready do
        {:ok, state} ->
          Logger.info("VSCode server started successfully on port #{state.tcp_port}")
          state

        {:error, error, state} ->
          stop(named(state))
          raise error
      end
    after
      File.rm_rf(dir)
    end
  end

  defp await_ready(%{port: port} = state, deadline) do
    wait = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, {_, "openhands-pgid " <> pgid}}} when state.os_pid == nil ->
        await_ready(%{state | os_pid: String.to_integer(String.trim(pgid))}, deadline)

      {^port, {:data, {_, line}}} ->
        if String.contains?(line, "OpenHands editor ready"),
          do: state,
          else: await_ready(state, deadline)

      {^port, {:exit_status, _}} ->
        raise StartFailed, state: %{state | exited: true}
    after
      wait -> raise StartFailed, state: state
    end
  end

  # The group's id, if the adapter said it after all.
  defp named(%{os_pid: nil, port: port} = state) do
    receive do
      {^port, {:data, {_, "openhands-pgid " <> pgid}}} ->
        %{state | os_pid: String.to_integer(String.trim(pgid))}
    after
      0 -> state
    end
  end

  defp named(state), do: state

  defp stop(%{port: nil}), do: :ok

  defp stop(%{port: port, os_pid: nil}) do
    if Port.info(port), do: Port.close(port)
    :ok
  end

  defp stop(%{port: port, os_pid: os_pid, tcp_port: tcp_port} = state) do
    # One deadline for the exit and the port's release (`_wait_for_exit`
    # under `wait_for(..., 5)`), then SIGKILL and wait for the exit.
    deadline = System.monotonic_time(:millisecond) + @stop_ms
    signal(os_pid, "TERM")
    # An exit already seen is not waited for again.
    exited = state.exited or exited?(port, deadline)

    unless exited and await_port(tcp_port, deadline) do
      Logger.warning("VSCode server did not stop gracefully, killing process")
      signal(os_pid, "KILL")
      exited or exited?(port, System.monotonic_time(:millisecond) + @stop_ms)
    end

    if Port.info(port), do: Port.close(port)
    :ok
  catch
    _, _ -> :ok
  end

  defp exited?(port, deadline) do
    receive do
      {^port, {:exit_status, _}} -> true
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> false
    end
  end

  # The adapter leads its own group, so its pid is the group's id even
  # after it exited; node's children go with it.
  defp signal(os_pid, sig),
    do: System.cmd("kill", ["-s", sig, "--", "-#{os_pid}"], stderr_to_stdout: true)

  # Nothing says when node let go of the port: polled, until the deadline.
  defp await_port(tcp_port, deadline) do
    cond do
      port_free?(tcp_port) -> true
      System.monotonic_time(:millisecond) > deadline -> false
      true -> Process.sleep(100) && await_port(tcp_port, deadline)
    end
  end

  defp port_free?(tcp_port) do
    case :gen_tcp.listen(tcp_port, ip: {127, 0, 0, 1}, reuseaddr: true) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        true

      {:error, _} ->
        false
    end
  end

  # The server's environment without the credentials (`sanitized_env`):
  # the ones it drops are unset for the child.
  defp environment do
    keep = Env.sanitized()

    dropped =
      for {name, _} <- System.get_env(), not Map.has_key?(keep, name), do: {~c"#{name}", false}

    dropped ++ for({name, value} <- keep, do: {~c"#{name}", ~c"#{value}"})
  end

  defp root, do: System.get_env("CODE_SERVER_ROOT") || "/openhands/.code-server"

  defp proxy_script, do: Application.app_dir(:actor_box, "priv/code_server_proxy.cjs")

  defp build_url(state, base_url, workspace_dir) do
    if state.token == nil or not alive?(state) do
      nil
    else
      base = String.trim_trailing(base_url || "http://localhost:#{state.tcp_port}", "/")

      base =
        if state.base_path not in [nil, ""],
          do: base <> "/" <> String.trim(state.base_path, "/"),
          else: base

      # `urlencode(..., quote_via=quote, safe="/")`.
      encode = &URI.encode(&1, fn c -> URI.char_unreserved?(c) or c == ?/ end)
      "#{base}/?tkn=#{encode.(state.token)}&folder=#{encode.(workspace_dir)}"
    end
  end
end
