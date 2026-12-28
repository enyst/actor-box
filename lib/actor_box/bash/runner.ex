defmodule ActorBox.Bash.Runner do
  @moduledoc """
  One bash command, as `BashEventService._execute_bash_command` runs it:
  `/bin/sh -c <command>` in its own session (signals go to the whole
  process group), in the command's `cwd`, with the server's sanitized
  environment, stdin closed. Standard output and error are read
  separately (stderr through a FIFO); either one past 1 MiB characters is
  published as a `BashOutput` of that size, and when the command ends a
  last `BashOutput` carries what is left of both and the exit code.

  On timeout the group gets SIGTERM, then SIGKILL a second later, and the
  exit code is -1. A stop sends the same signals; the command's own exit
  code is then reported, as Python's negative code when the shell died of
  that signal.

  Differences: Python decodes each 8 KiB read on its own, so a character
  split across two reads becomes two U+FFFD; here only bytes that are not
  UTF-8 do. A shell killed by a signal the server did not send reports
  128+N, as the shell does, where Python reports -N.
  """

  require Logger

  alias ActorBox.Bash
  alias ActorBox.Bash.Store
  alias ActorBox.PyJSON.Object

  @max_chars 1024 * 1024
  @grace_ms 1000

  @doc false
  def run(service, command) do
    id = Object.get(command, "id")

    try do
      execute(service, command)
    rescue
      e ->
        Logger.error(
          "Error executing bash command (command_id=#{id}, error_type=#{inspect(e.__struct__)})"
        )

        failed(service, id, Exception.message(e))
    after
      Bash.finished(service, id)
    end
  end

  defp failed(service, id, message) do
    emit(
      service,
      Store.output(id, 0, exit_code: -1, stderr: "Error executing command: #{message}")
    )
  end

  defp emit(service, event) do
    Store.save(service.dir, event, service.cipher)
    Bash.publish(service, event)
  end

  defp execute(service, command) do
    id = Object.get(command, "id")
    cwd = Object.get(command, "cwd")

    case cwd_error(cwd) do
      nil -> spawn_command(service, command, id, cwd)
      message -> failed(service, id, message)
    end
  end

  # What Popen raises for a cwd it cannot enter.
  defp cwd_error(nil), do: nil

  defp cwd_error(cwd) do
    case File.stat(cwd) do
      {:ok, %{type: :directory}} ->
        if executable?(cwd), do: nil, else: "[Errno 13] Permission denied: #{repr(cwd)}"

      {:ok, _} ->
        "[Errno 20] Not a directory: #{repr(cwd)}"

      {:error, :enoent} ->
        "[Errno 2] No such file or directory: #{repr(cwd)}"

      {:error, :enotdir} ->
        "[Errno 20] Not a directory: #{repr(cwd)}"

      {:error, :eacces} ->
        "[Errno 13] Permission denied: #{repr(cwd)}"

      {:error, reason} ->
        "#{reason}: #{repr(cwd)}"
    end
  end

  defp executable?(dir) do
    case System.cmd("/bin/sh", ["-c", "cd \"$1\"", "sh", dir], stderr_to_stdout: true) do
      {_, 0} -> true
      _ -> false
    end
  end

  defp repr(path), do: ActorBox.Settings.Validators.py_repr(path)

  defp spawn_command(service, command, id, cwd) do
    Process.flag(:trap_exit, true)
    tmp = Path.join(System.tmp_dir!(), "actor-box-bash-" <> id)
    File.rm_rf!(tmp)
    File.mkdir_p!(tmp)
    File.chmod!(tmp, 0o700)
    fifo = Path.join(tmp, "stderr")
    {_, 0} = System.cmd("mkfifo", ["-m", "600", fifo])

    # Whatever happens, the FIFO, its folder and its reader go.
    try do
      run_ports(service, command, id, cwd, tmp, fifo)
    after
      with port when is_port(port) <- Process.get(:bash_stderr_port), do: close(port)
      File.rm_rf(tmp)
    end
  end

  defp run_ports(service, command, id, cwd, tmp, fifo) do
    env = env()

    err =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        args: ["-c", "exec cat -- \"$1\"", "sh", fifo],
        env: env
      ])

    Process.put(:bash_stderr_port, err)
    script = "exec </dev/null 2>\"$1\"; exec /bin/sh -c \"$0\""

    main =
      Port.open(
        {:spawn_executable, "/bin/sh"},
        [
          :binary,
          :exit_status,
          args: ["-c", script, Object.get(command, "command"), fifo],
          env: env
        ] ++
          if(cwd, do: [cd: cwd], else: [])
      )

    # A quick command can be gone (its port closed) already: nothing left
    # to signal then.
    os_pid =
      case Port.info(main, :os_pid) do
        {:os_pid, pid} -> pid
        nil -> nil
      end

    timeout = Object.get(command, "timeout")
    timer = Process.send_after(self(), :timeout, max(timeout, 0) * 1000)

    state = %{
      service: service,
      id: id,
      main: main,
      err: err,
      os_pid: os_pid,
      order: 0,
      out: "",
      out_tail: "",
      err_buf: "",
      err_tail: "",
      status: nil,
      err_done: false,
      signalled: nil,
      stoppers: [],
      timed_out: false,
      timeout: timeout,
      tmp: tmp
    }

    state = loop(state)
    Process.cancel_timer(timer)
    finish(state)
  end

  defp env do
    wanted = ActorBox.Tools.Terminal.Env.sanitized()
    unset = for {k, _} <- System.get_env(), not Map.has_key?(wanted, k), do: {~c"#{k}", false}
    unset ++ for({k, v} <- wanted, do: {~c"#{k}", ~c"#{v}"})
  end

  defp loop(%{status: status, err_done: true} = state) when status != nil, do: state

  defp loop(state) do
    %{main: main, err: err} = state

    receive do
      {^main, {:data, data}} ->
        loop(read(state, :out, data))

      {^err, {:data, data}} ->
        loop(read(state, :err, data))

      {^main, {:exit_status, status}} ->
        state = reply_stoppers(%{state | status: status})
        if state.err_done, do: state, else: drain_err(state)

      {^err, {:exit_status, _}} ->
        loop(%{state | err_done: true})

      {:stop, from, ref} ->
        signal(state.os_pid, "TERM")
        Process.send_after(self(), {:escalate, :stop}, @grace_ms)
        loop(%{state | signalled: "TERM", stoppers: [{from, ref} | state.stoppers]})

      {:escalate, :stop} ->
        if state.stoppers != [] do
          signal(state.os_pid, "KILL")
          loop(%{state | signalled: "KILL"})
        else
          loop(state)
        end

      :timeout ->
        Logger.warning(
          "Command timed out after #{state.timeout} seconds (command_id=#{state.id})"
        )

        timed_out(state)

      # Shut down (the service closing): the command is killed, its FIFO
      # removed, and no final output written, as a cancelled task does.
      {:EXIT, _, reason} when reason != :normal ->
        signal(state.os_pid, "KILL")
        close(state.main)
        close(state.err)
        File.rm_rf(state.tmp)
        exit(reason)

      {:EXIT, _, _} ->
        loop(state)
    end
  end

  # stderr's FIFO closes with the command (and its children); read what
  # is still in flight.
  defp drain_err(state) do
    err = state.err

    receive do
      {^err, {:data, data}} -> drain_err(read(state, :err, data))
      {^err, {:exit_status, _}} -> %{state | err_done: true}
    after
      @grace_ms -> %{state | err_done: true}
    end
  end

  defp reply_stoppers(state) do
    for {from, ref} <- state.stoppers, do: send(from, {ref, :stopped})
    %{state | stoppers: []}
  end

  # TimeoutError: SIGTERM, a second, SIGKILL, a second; the reads stop.
  defp timed_out(state) do
    signal(state.os_pid, "TERM")

    state =
      case wait_exit(state, @grace_ms) do
        {:exited, state} ->
          state

        {:running, state} ->
          signal(state.os_pid, "KILL")

          case wait_exit(state, @grace_ms) do
            {:exited, state} ->
              state

            {:running, state} ->
              Logger.error("Failed to kill process (command_id=#{state.id})")
              state
          end
      end

    reply_stoppers(%{state | timed_out: true, status: -1, err_done: true})
  end

  defp wait_exit(state, ms) do
    main = state.main
    deadline = System.monotonic_time(:millisecond) + ms

    receive do
      {^main, {:exit_status, _}} ->
        {:exited, state}

      {^main, {:data, _}} ->
        wait_exit(state, max(deadline - System.monotonic_time(:millisecond), 0))
    after
      ms -> {:running, state}
    end
  end

  defp signal(nil, _sig), do: :ok

  defp signal(os_pid, sig),
    do: System.cmd("kill", ["-#{sig}", "--", "-#{os_pid}"], stderr_to_stdout: true)

  defp close(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} ->
        System.cmd("kill", ["-KILL", "#{pid}"], stderr_to_stdout: true)
        Port.close(port)

      nil ->
        :ok
    end
  catch
    _, _ -> :ok
  end

  ## Output

  defp read(state, stream, data) do
    {buf_key, tail_key} = if stream == :out, do: {:out, :out_tail}, else: {:err_buf, :err_tail}
    {text, tail} = decode(Map.fetch!(state, tail_key) <> data)

    state =
      state |> Map.put(tail_key, tail) |> Map.put(buf_key, Map.fetch!(state, buf_key) <> text)

    split(state, stream, buf_key)
  end

  defp split(state, stream, buf_key) do
    buffer = Map.fetch!(state, buf_key)

    case split_chars(buffer, @max_chars) do
      {chunk, rest} when rest != "" ->
        field = if stream == :out, do: :stdout, else: :stderr
        emit(state.service, Store.output(state.id, state.order, [{field, chunk}]))
        split(%{Map.put(state, buf_key, rest) | order: state.order + 1}, stream, buf_key)

      _ ->
        state
    end
  end

  # The first `n` characters (code points) of a UTF-8 text, and the rest.
  defp split_chars(text, n) when byte_size(text) <= n, do: {text, ""}

  defp split_chars(text, n) do
    offset = offset(text, n, 0)
    <<chunk::binary-size(^offset), rest::binary>> = text
    {chunk, rest}
  end

  defp offset(_text, 0, at), do: at

  defp offset(text, n, at) do
    case text do
      <<_::binary-size(^at)>> ->
        at

      <<_::binary-size(^at), c, _::binary>> ->
        width =
          cond do
            c < 0x80 -> 1
            c < 0xE0 -> 2
            c < 0xF0 -> 3
            true -> 4
          end

        offset(text, n - 1, at + width)
    end
  end

  # Valid UTF-8 text (invalid bytes as U+FFFD) and an unfinished sequence
  # at the end, kept for the next read.
  defp decode(bytes) do
    {head, tail} = unfinished(bytes)
    {String.replace_invalid(head), tail}
  end

  defp unfinished(bytes) do
    size = byte_size(bytes)

    Enum.find_value(1..min(3, size)//1, {bytes, ""}, fn back ->
      lead = :binary.at(bytes, size - back)

      need =
        cond do
          lead in 0xC2..0xDF -> 2
          lead in 0xE0..0xEF -> 3
          lead in 0xF0..0xF4 -> 4
          true -> nil
        end

      cond do
        lead in 0x80..0xBF ->
          nil

        need != nil and need > back ->
          {binary_part(bytes, 0, size - back), binary_part(bytes, size - back, back)}

        true ->
          {bytes, ""}
      end
    end)
  end

  defp finish(state) do
    out = state.out <> String.replace_invalid(state.out_tail)
    err = state.err_buf <> String.replace_invalid(state.err_tail)

    exit_code =
      cond do
        state.timed_out ->
          -1

        state.signalled != nil and state.status == 128 + signum(state.signalled) ->
          -signum(state.signalled)

        true ->
          state.status
      end

    emit(
      state.service,
      Store.output(state.id, state.order,
        exit_code: exit_code,
        stdout: if(out == "", do: nil, else: out),
        stderr: if(err == "", do: nil, else: err)
      )
    )
  end

  defp signum("TERM"), do: 15
  defp signum("KILL"), do: 9
end
