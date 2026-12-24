defmodule ActorBox.Tools.Terminal.Tmux do
  @moduledoc """
  The tmux side of the SDK's terminal (`TmuxTerminal`, `TmuxPanePool` and
  the libtmux calls under them), as tmux commands run one per process the
  way libtmux runs them: the same arguments in the same order (`-t
  <target>` right after the command, `;`-joined commands where the SDK
  joins them, the trailing-`;` escape), so tmux sees and echoes the same
  keys and `capture-pane` gives the same screen.

  A server is one socket (`openhands-<32 hex>`) under `$TMUX_TMPDIR/tmux-<uid>`
  holding one session whose first window is an inert `/usr/bin/env -i
  /bin/cat`; each pane is a window of its own running `nice -n 10
  /bin/bash -i` (the SDK's process-priority prefix), configured with the
  PS1 metadata prompt.
  """

  alias ActorBox.Tools.Terminal.Env

  @ps1_end "\n###PS1END###"
  @width 256
  @height 200
  @history_limit 10_000
  @owner_option "@openhands_socket_owner_pid"
  @creation_lock ".openhands-socket-creation.lock"
  @batch_bytes 8000
  @shell_prompt_timeout_ms 10_000
  @clear_prompt_timeout_ms 5_000

  defmodule Error do
    @moduledoc "A tmux command that failed (libtmux's `LibTmuxException`)."
    defexception [:message]
  end

  @specials %{
    "ENTER" => "Enter",
    "TAB" => "Tab",
    "BS" => "BSpace",
    "ESC" => "Escape",
    "UP" => "Up",
    "DOWN" => "Down",
    "LEFT" => "Left",
    "RIGHT" => "Right",
    "HOME" => "Home",
    "END" => "End",
    "PGUP" => "PPage",
    "PGDN" => "NPage",
    "C-L" => "C-l",
    "C-D" => "C-d",
    "C-C" => "C-c"
  }

  @doc "`CmdOutputMetadata.to_ps1_prompt()`."
  def ps1 do
    json =
      "{\n  \"pid\": \"$!\",\n  \"exit_code\": \"$?\",\n  \"username\": \"\\\\u\",\n  \"hostname\": \"\\\\h\",\n  \"working_dir\": \"$(pwd)\",\n  \"py_interpreter_path\": \"$(command -v python || echo \\\"\\\")\"\n}"

    "\n###PS1JSON###\n" <> String.replace(json, ~s("), ~s(\\")) <> @ps1_end <> "\n"
  end

  @doc "The socket directory: `$TMUX_TMPDIR/tmux-<uid>` (`/tmp` by default)."
  def socket_dir do
    Path.join(System.get_env("TMUX_TMPDIR") || "/tmp", "tmux-#{uid()}")
  end

  @doc false
  def uid do
    case :persistent_term.get({__MODULE__, :uid}, nil) do
      nil ->
        {out, 0} = System.cmd("id", ["-u"])
        uid = String.trim(out)
        :persistent_term.put({__MODULE__, :uid}, uid)
        uid

      uid ->
        uid
    end
  end

  ## Running tmux

  @doc """
  Run one tmux client on `socket` (`{:name, name}` for `-L`, `{:path, path}`
  for `-S`): `{:ok, lines}` (stdout split on newlines, trailing empty lines
  dropped, decoded as UTF-8 with invalid bytes backslash-escaped) or
  `{:error, message}`.
  """
  def cmd(socket, args, opts \\ []) do
    argv = socket_args(socket) ++ args

    {out, status} =
      System.cmd(executable(), argv, [stderr_to_stdout: true] ++ Keyword.take(opts, [:env]))

    text = out |> decode() |> universal_newlines()

    if status == 0 do
      {:ok, lines(text)}
    else
      {:error, text |> String.split("\n", trim: true) |> Enum.join(" ")}
    end
  end

  defp socket_args({:name, name}), do: ["-L" <> name]
  defp socket_args({:path, path}), do: ["-S", path]

  @doc false
  def executable, do: System.find_executable("tmux") || "tmux"

  @doc "Whether tmux is installed (`_is_tmux_available`)."
  def available?, do: System.find_executable("tmux") != nil

  defp cmd!(socket, args) do
    case cmd(socket, args) do
      {:ok, lines} -> lines
      {:error, message} -> raise Error, message: message
    end
  end

  defp lines(text) do
    text
    |> String.split("\n")
    |> Enum.reverse()
    |> Enum.drop_while(&(&1 == ""))
    |> Enum.reverse()
  end

  # Python's text mode: universal newlines.
  defp universal_newlines(text),
    do: text |> String.replace("\r\n", "\n") |> String.replace("\r", "\n")

  @doc """
  UTF-8 decoding with `errors="backslashreplace"`: each byte that is not
  part of a valid sequence becomes `\\xNN`.
  """
  def decode(bytes), do: decode(bytes, [])

  defp decode(<<>>, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp decode(bytes, acc) do
    case :unicode.characters_to_binary(bytes, :utf8, :utf8) do
      valid when is_binary(valid) -> decode(<<>>, [valid | acc])
      {:incomplete, valid, rest} -> decode_invalid(rest, [valid | acc])
      {:error, valid, rest} -> decode_invalid(rest, [valid | acc])
    end
  end

  defp decode_invalid(<<byte, rest::binary>>, acc) do
    hex = byte |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(2, "0")
    decode(rest, ["\\x" <> hex | acc])
  end

  @doc "libtmux's `escape_trailing_separator`."
  def escape_trailing_separator(value) do
    if String.ends_with?(value, ";"),
      do: binary_part(value, 0, byte_size(value) - 1) <> "\\;",
      else: value
  end

  # _tmux_literal: Format.escape (`#` kept literal), then the trailing `;`.
  defp literal(text), do: text |> String.replace("#", "\#{a:35}") |> escape_trailing_separator()

  ## A pool's server and session

  @doc """
  `_new_owned_session` for a pane pool: a fresh socket and its session
  (start directory `work_dir`, 256x200), the owner recorded, the
  environment set on the session and the history limit raised. Returns
  `%{socket:, session_id:, initial_window:}`.
  """
  def new_server(work_dir, env) do
    name = "openhands-" <> hex32()
    dir = socket_dir()
    path = Path.join(dir, name)

    {socket, dir} =
      if byte_size(real_path(path)) > 107 do
        fallback = Path.join("/tmp", "tmux-#{uid()}")
        {{:path, Path.join(fallback, name)}, fallback}
      else
        {{:name, name}, dir}
      end

    session_name = "openhands-pool-None-#{ActorBox.Conversations.EventLog.uuid4()}"

    try do
      session_id =
        with_creation_lock(dir, fn ->
          server_env = env |> Map.delete("TMUX")

          args = [
            "new-session",
            "-dP",
            "-F\#{session_id}",
            "-s",
            literal(session_name),
            "-c",
            literal(Path.expand(work_dir)),
            "-x",
            Integer.to_string(@width),
            "-y",
            Integer.to_string(@height),
            "/usr/bin/env",
            "-i",
            "/bin/cat"
          ]

          case cmd(socket, args, env: Env.full(server_env)) do
            {:ok, [id | _]} ->
              _ = cmd(socket, ["set-option", "-g", @owner_option, System.pid()])
              id

            {:ok, []} ->
              raise Error, message: "tmux new-session printed no session id"

            {:error, message} ->
              raise Error, message: message
          end
        end)

      run_batched(
        socket,
        Enum.map(Enum.sort(env), fn {k, v} -> ["set-environment", "-t", session_id, k, v] end) ++
          [["set-option", "-t", session_id, "history-limit", Integer.to_string(@history_limit)]]
      )

      [initial | _] = cmd!(socket, ["list-windows", "-t", session_id, "-F\#{window_id}"])
      %{socket: socket, session_id: session_id, initial_window: initial}
    rescue
      error ->
        kill_server(socket)
        reraise error, __STACKTRACE__
    end
  end

  # os.path.realpath of the socket path (its directory may be a link).
  defp real_path(path) do
    dir = Path.dirname(path)

    case System.cmd("realpath", ["-m", dir], stderr_to_stdout: true) do
      {out, 0} -> Path.join(String.trim(out), Path.basename(path))
      _ -> path
    end
  end

  # _socket_creation_lock: the socket directory made 0700, then the
  # cross-process lock file in it.
  defp with_creation_lock(dir, fun) do
    File.mkdir_p!(dir)
    _ = File.chmod(dir, 0o700)
    ActorBox.FileLock.with_lock(Path.join(dir, @creation_lock), fun)
  end

  # run_tmux_commands: as few tmux processes as 8000 bytes allow; a command
  # with an argument ending in `;` runs alone.
  defp run_batched(socket, commands) do
    run = fn
      [] ->
        :ok

      args ->
        case cmd(socket, args) do
          {:ok, _} -> :ok
          {:error, message} -> raise Error, message: "tmux #{hd(args)} stderr: #{message}"
        end
    end

    batch =
      Enum.reduce(commands, [], fn command, batch ->
        cond do
          Enum.any?(command, &String.ends_with?(&1, ";")) ->
            run.(drop_last(batch))
            run.(command)
            []

          batch != [] and
              Enum.sum(Enum.map(batch ++ command, &(byte_size(&1) + 1))) > @batch_bytes ->
            run.(drop_last(batch))
            command ++ [";"]

          true ->
            batch ++ command ++ [";"]
        end
      end)

    run.(drop_last(batch))
  end

  defp drop_last([]), do: []
  defp drop_last(list), do: Enum.drop(list, -1)

  @doc "Kill a server (its sessions and windows with it)."
  def kill_server(socket) do
    _ = cmd(socket, ["kill-server"])
    :ok
  end

  ## Panes

  @doc """
  `TmuxPanePool._create_pane`: a window named `name` in the pool's
  session running the task shell, its shell configured
  (`_initialize_shell`). Returns `%{window:, pane:}`.
  """
  def new_pane(server, name, work_dir, env) do
    args =
      ["new-window", "-t", server.session_id <> ":", "-dP", "-F\#{window_id} \#{pane_id}"] ++
        ["-n", name, "-c", literal(Path.expand(work_dir))] ++
        Env.priority_prefix(env) ++ ["/bin/bash", "-i"]

    [ids | _] = cmd!(server.socket, args)
    [window, pane] = String.split(ids, " ")
    pane = %{window: window, pane: pane}

    try do
      initialize_shell(server.socket, pane.pane)
    rescue
      error ->
        _ = cmd(server.socket, ["kill-window", "-t", window])
        reraise error, __STACKTRACE__
    end

    pane
  end

  defp initialize_shell(socket, pane) do
    command =
      "set +H; export PROMPT_COMMAND='export PS1=\"#{ps1()}\"'; export PS2=\"\"; clear"

    marker_start = "__OH_TMUX_READY_#{hex32()}_"
    marker = marker_start <> "__"

    send_raw(
      socket,
      pane,
      ~s(#{command}; printf "%s%s\\n" "#{marker_start}" "__" > /dev/tty)
    )

    cmd!(socket, ["send-keys", "-t", pane, "Enter"])
    deadline = System.monotonic_time(:millisecond) + @shell_prompt_timeout_ms
    wait_ready(socket, pane, marker, deadline)
    cmd!(socket, ["clear-history", "-t", pane])
  end

  defp wait_ready(socket, pane, marker, deadline) do
    content = capture(socket, pane)

    ready =
      case :binary.match(content, marker) do
        {at, len} ->
          rest = binary_part(content, at + len, byte_size(content) - at - len)
          :binary.match(rest, @ps1_end) != :nomatch

        :nomatch ->
          false
      end

    cond do
      ready ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        raise Error, message: "Timed out waiting for the tmux shell prompt"

      true ->
        Process.sleep(10)
        wait_ready(socket, pane, marker, deadline)
    end
  end

  # pane.send_keys(text) with libtmux's defaults: not literal, Enter apart.
  defp send_raw(socket, pane, text),
    do: cmd!(socket, ["send-keys", "-t", pane, "--", escape_trailing_separator(text)])

  @doc "Kill a window."
  def kill_window(socket, window) do
    _ = cmd(socket, ["kill-window", "-t", window])
    :ok
  end

  ## The terminal interface

  @doc """
  `TmuxTerminal._capture_pane`: the whole history and screen, wrapped lines
  joined, each line's trailing whitespace dropped.
  """
  def capture(socket, pane) do
    socket
    |> cmd!(["capture-pane", "-t", pane, "-J", "-pS", "-"])
    |> Enum.map_join("\n", &ActorBox.Tools.Terminal.Text.rstrip/1)
  end

  @doc "`TmuxTerminal.send_keys(text, enter)`."
  def send_keys(socket, pane, text, enter \\ true) do
    upper = text |> ActorBox.Tools.Terminal.Text.strip() |> String.upcase()

    cond do
      Map.has_key?(@specials, upper) ->
        cmd!(socket, ["send-keys", "-t", pane, "--", @specials[upper]])

      ctrl = parse_ctrl_key(text) ->
        cmd!(socket, ["send-keys", "-t", pane, "--", ctrl])

      enter and not String.ends_with?(text, "\n") ->
        send_then_enter(socket, pane, ["-l", "--", text])

      true ->
        cmd!(socket, ["send-keys", "-t", pane, "-l", "--", escape_trailing_separator(text)])
    end

    :ok
  end

  # _send_then_enter: the keys and Enter in one tmux process, unless the
  # last argument ends in `;` (tmux would read it as a separator).
  defp send_then_enter(socket, pane, args) do
    if String.ends_with?(List.last(args), ";") do
      cmd!(socket, ["send-keys", "-t", pane | args])
      cmd!(socket, ["send-keys", "-t", pane, "Enter"])
    else
      cmd!(socket, ["send-keys", "-t", pane | args] ++ [";", "send-keys", "-t", pane, "Enter"])
    end
  end

  @doc "`parse_ctrl_key`: `C-x`, `CTRL-x` or `CTRL+x` as `C-x`, else nil."
  def parse_ctrl_key(text) do
    upper = text |> ActorBox.Tools.Terminal.Text.strip() |> String.upcase()

    key =
      cond do
        String.starts_with?(upper, "C-") -> binary_part(upper, 2, byte_size(upper) - 2)
        String.starts_with?(upper, "CTRL-") -> binary_part(upper, 5, byte_size(upper) - 5)
        String.starts_with?(upper, "CTRL+") -> binary_part(upper, 5, byte_size(upper) - 5)
        true -> nil
      end

    case key do
      <<c>> when c in ?A..?Z -> "C-" <> String.downcase(key)
      _ -> nil
    end
  end

  @doc """
  `TmuxTerminal.clear_screen`: `clear` and Enter, 0.1 s, `clear-history`,
  then up to 5 s for the prompt to be drawn again.
  """
  def clear_screen(socket, pane) do
    send_then_enter(socket, pane, ["clear"])
    Process.sleep(100)
    cmd!(socket, ["clear-history", "-t", pane])
    wait_prompt(socket, pane, System.monotonic_time(:millisecond) + @clear_prompt_timeout_ms)
  end

  defp wait_prompt(socket, pane, deadline) do
    case safe_capture(socket, pane) do
      {:ok, screen} ->
        cond do
          ends_with_prompt?(screen) -> :ok
          System.monotonic_time(:millisecond) >= deadline -> :ok
          true -> Process.sleep(10) && wait_prompt(socket, pane, deadline)
        end

      :error ->
        :ok
    end
  end

  defp safe_capture(socket, pane) do
    {:ok, capture(socket, pane)}
  rescue
    Error -> :error
  end

  @doc "Whether a screen ends with the prompt's end marker."
  def ends_with_prompt?(screen),
    do:
      screen |> ActorBox.Tools.Terminal.Text.rstrip() |> String.ends_with?(String.trim(@ps1_end))

  @doc "`TmuxTerminal.interrupt`: Ctrl+C."
  def interrupt(socket, pane) do
    _ = cmd(socket, ["send-keys", "-t", pane, "--", "C-c"])
    :ok
  end

  @doc false
  def hex32, do: :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
end
