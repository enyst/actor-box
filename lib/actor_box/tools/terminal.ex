defmodule ActorBox.Tools.Terminal do
  @moduledoc """
  The SDK's `terminal` tool (`TerminalExecutor` in pool mode, over
  `TerminalSession` and `TmuxTerminal`), as Python runs it in the default
  local setup: tmux is installed, so each conversation gets a pane pool,
  one tmux server and session of its own, created at its first command,
  whose panes are persistent `bash -i` shells started in the workspace's
  working directory. A command is typed into a pane (`send-keys`), the
  pane is read back (`capture-pane`) until the PS1 metadata prompt shows
  again, and the output between the prompts becomes the observation, with
  the exit code and working directory the prompt carries.

  The tool calls of a run come one at a time (actor-box runs a batch in
  order, as Python's default `tool_concurrency_limit` of 1 does), so a
  conversation uses one pane: its working directory and environment carry
  over from call to call, and a command still running after a timeout is
  the one a follow-up (`is_input`, an empty command, `C-x`) talks to. An
  independent command after a timeout first interrupts it
  (`_prepare_pooled_session`). `reset` replaces the pane with a fresh one.

  Ported: the literal-argument hint, `reset` (alone or with a command; not
  with `is_input`), the multiple-commands refusal, follow-ups with nothing
  running, the soft timeout (no new output for 30 s), the hard timeout
  (`timeout`), special keys, the heredoc completion boundary, stripping
  the command's echo, the terminal-query filter, output truncation at
  30,000 characters, the secrets the command names exported first and
  every secret value masked, and the observation's LLM text
  (`TerminalObservation.to_llm_content`, whose own truncation saves the
  full text under the conversation's `observations/`).

  Not ported: the subprocess and PowerShell backends (no tmux), tool
  parameters (`no_change_timeout_seconds`, `max_observation_wait_seconds`,
  `env`, `username`, `shell_path`), the foreground timeout cap
  (`OH_RUNTIME_IDLE_TIMEOUT_SECONDS`), and interrupting a running command when the conversation is interrupted.
  Secrets come from `ActorBox.Secrets.Registry` (lookup secrets included,
  resolved afresh for each command that names them; a `GateError` refuses
  the command).
  """

  alias ActorBox.PyJSON
  alias ActorBox.Secrets.{Egress, Registry}
  alias ActorBox.Tools.FileEditor
  alias ActorBox.Tools.Terminal.{Bash, Env, Sessions, Text, Tmux}

  @max_output 30_000
  @no_change_timeout 30
  @poll_interval 0.5
  @min_poll_interval 0.02
  @ps1_regex ~r/^###PS1JSON###((?:(?!###PS1JSON###).)*?)###PS1END###/ms
  @boundary_marker_id ~r/__OH_COMMAND_FINISHED_[0-9a-f]{32}_/
  @notice "<response clipped><NOTE>Due to the max output limit, only part of the full response has been shown to you.</NOTE>"
  @timeout_message "You may wait longer to see additional output by sending empty command '', send other commands to interact with the current process, send keys (\"C-c\", \"C-z\", \"C-d\") to interrupt/kill the previous command before sending your new command, or use the timeout parameter in terminal for future commands."
  @reset_text "Terminal session has been reset. All previous environment variables and session state have been cleared."
  @error_header "[An error occurred during execution.]\n"
  @running [:continue, :no_change_timeout, :hard_timeout]
  @timeouts [:no_change_timeout, :hard_timeout]
  @recovery "The terminal session was reset because the underlying tmux server/session disappeared while running the previous command. This often happens when a command terminates the persistent shell, for example by ending with a top-level `exit` such as `exit $code`, or otherwise kills tmux. OpenHands rebuilt the terminal pool, but the interrupted command's result is not reliable and was not retried. Avoid top-level `exit` in future terminal commands; use a non-shell-exiting status check like `test \"$code\" -eq 0` or conditional shell logic instead. Please rerun any needed command."

  ## Running an action

  @doc """
  Run a `TerminalAction` dump (`command`, `is_input`, `timeout`, `reset`)
  for the conversation in `context` (`conv_dir`, `working_dir`, `secrets`:
  `{name, value}` pairs). `{:ok, observation}` (a `TerminalObservation`
  dump, secrets masked) or `{:error, message}` for the `ValueError` the
  executor raises.
  """
  def run(action, context) do
    action = %{
      command: get(action, "command") || "",
      is_input: get(action, "is_input") == true,
      timeout: get(action, "timeout"),
      reset: get(action, "reset") == true
    }

    cond do
      action.reset and action.is_input ->
        {:error, "Cannot use reset=True with is_input=True"}

      not action.is_input and literal_kind(action.command) != nil ->
        head = action.command |> Text.lstrip() |> Text.cp_slice(0, 60)

        {:ok,
         observation(literal_hint(literal_kind(action.command), py_repr(head)),
           is_error: true,
           command: action.command,
           exit_code: nil
         )}

      true ->
        {:ok, pooled(action, context)}
    end
  end

  # _LITERAL_ARG_HINT_TEMPLATE.
  defp literal_hint(kind, head) do
    "[Tool-argument error] The `command` argument looks like a Python/JSON #{kind}, not a shell command. It starts with: #{head}\n\n" <>
      "The `terminal` tool runs exactly ONE shell command at a time. To pass structured data or multi-line code:\n" <>
      "  - Write a script first with `file_editor` (command=\"create\", path=\"/tmp/run.py\", ...), then invoke it: `python /tmp/run.py`.\n" <>
      "  - Or use a heredoc inline, e.g.:\n        python - <<'EOF'\n        DATABASES = {'default': {...}}\n        # your code here\n        EOF\n\n" <>
      "Do not put a Python list/dict literal into the `command` field; the shell cannot interpret it."
  end

  defp get(%PyJSON.Object{} = object, key), do: PyJSON.Object.get(object, key)
  defp get(map, key) when is_map(map), do: Map.get(map, key)

  @doc "`looks_like_python_literal_argument`."
  def literal_kind(command) do
    case Text.lstrip(command) do
      <<?[, b, _::binary>> when b in [?{, ?", ?'] ->
        "list literal"

      <<?[, ?[, c, _::binary>> when c not in [?\s, ?\t] ->
        "nested list literal"

      <<?{, b, _::binary>> when b in [?", ?'] ->
        "dict literal"

      _ ->
        nil
    end
  end

  # Python's repr of a str: single quotes unless the text has a single
  # quote and no double quote.
  defp py_repr(text) do
    quote =
      if String.contains?(text, "'") and not String.contains?(text, "\""), do: "\"", else: "'"

    body =
      text
      |> String.replace("\\", "\\\\")
      |> String.replace("\n", "\\n")
      |> String.replace("\r", "\\r")
      |> String.replace("\t", "\\t")

    body = if quote == "'", do: String.replace(body, "'", "\\'"), else: body
    quote <> body <> quote
  end

  ## The pool

  defp pooled(action, context) do
    key = Path.expand(context.conv_dir)

    try do
      executor = Sessions.get(key) || init_executor(key, context.working_dir)
      {observation, executor} = execute_pooled(executor, action, context)
      Sessions.put(key, executor)
      observation
    rescue
      error in Tmux.Error ->
        # _recover_tmux_pool: the pool rebuilt, the command not retried.
        Sessions.close(key)

        observation(
          "#{@recovery}\n\nOriginal tmux error: #{error.message}",
          is_error: true,
          command: if(action.command == "", do: "[RESET]", else: action.command),
          exit_code: -1
        )
    catch
      # A GateError while preparing the command's secrets: the error as the
      # observation, the command not run (the pane goes back unchanged).
      {:gate, message} ->
        observation(message, is_error: true, command: action.command, exit_code: nil)
    end
  end

  defp init_executor(key, working_dir) do
    env = Env.build()
    server = Tmux.new_server(working_dir, env)
    Sessions.register(key, server.socket)

    executor = %{
      server: server,
      work_dir: working_dir,
      env: env,
      panes: [],
      available: [],
      unfinished: nil,
      sessions: %{},
      windows: %{}
    }

    Sessions.put(key, executor)
    executor
  end

  defp follow_up?(action) do
    command = Text.strip(action.command)

    action.is_input or command == "" or
      (String.starts_with?(command, "C-") and String.length(command) == 3)
  end

  defp execute_pooled(ex, action, context) do
    follow_up = follow_up?(action)
    {pane, ex} = checkout(ex, if(follow_up, do: ex.unfinished))

    {pane, ex, reset_text} =
      if action.reset do
        {new_pane, ex} = replace(ex, pane)
        {new_pane, ex, @reset_text}
      else
        {pane, ex, nil}
      end

    if reset_text != nil and Text.strip(action.command) == "" do
      ex = checkin(ex, pane)
      {observation(reset_text, command: "[RESET]", exit_code: 0), ex}
    else
      session = Map.get(ex.sessions, pane) || new_session(ex.work_dir)

      session =
        if follow_up and pane == ex.unfinished and session.prev_status in @running,
          do: session,
          else: prepare_pooled(ex, pane, session)

      cmd_action =
        if reset_text == nil,
          do: action,
          else: %{action | is_input: false, reset: false}

      session = export_envs(ex, pane, session, cmd_action, context)
      {obs, session} = execute(ex, pane, session, cmd_action)

      ex = %{ex | sessions: Map.put(ex.sessions, pane, session)}

      ex =
        cond do
          session.prev_status in @running -> %{ex | unfinished: pane}
          ex.unfinished == pane -> %{ex | unfinished: nil}
          true -> ex
        end

      obs =
        if reset_text != nil,
          do: %{
            obs
            | text: reset_text <> "\n\n" <> obs.text,
              command: "[RESET] " <> action.command
          },
          else: obs

      ex = checkin(ex, pane)
      {mask_observation(obs, context), ex}
    end
  end

  defp checkout(ex, prefer) do
    cond do
      prefer != nil and prefer in ex.available ->
        {prefer, %{ex | available: List.delete(ex.available, prefer)}}

      ex.available != [] ->
        [pane | rest] = ex.available
        {pane, %{ex | available: rest}}

      true ->
        create_pane(ex)
    end
  end

  defp checkin(ex, pane) do
    if pane in ex.panes, do: %{ex | available: ex.available ++ [pane]}, else: ex
  end

  defp create_pane(ex) do
    name = "pane-#{length(ex.panes)}"
    %{window: window, pane: pane} = Tmux.new_pane(ex.server, name, ex.work_dir, ex.env)

    ex =
      if ex.server.initial_window do
        Tmux.kill_window(ex.server.socket, ex.server.initial_window)
        %{ex | server: %{ex.server | initial_window: nil}}
      else
        ex
      end

    {pane, %{ex | panes: ex.panes ++ [pane], windows: Map.put(ex.windows, pane, window)}}
  end

  # TmuxPanePool.replace: the new pane made before the old window dies (tmux
  # ends the session with its last window).
  defp replace(ex, old) do
    {new, ex} = create_pane(ex)
    Tmux.kill_window(ex.server.socket, Map.fetch!(ex.windows, old))

    {new,
     %{
       ex
       | panes: List.delete(ex.panes, old),
         available: List.delete(ex.available, old),
         sessions: Map.delete(ex.sessions, old),
         windows: Map.delete(ex.windows, old),
         unfinished: if(ex.unfinished == old, do: nil, else: ex.unfinished)
     }}
  end

  # _prepare_pooled_session: an unfinished command interrupted (up to 2 s
  # for the prompt), the screen cleared, and the session's state forgotten.
  defp prepare_pooled(ex, pane, session) do
    if session.prev_status in @running do
      socket = ex.server.socket
      Tmux.interrupt(socket, pane)
      wait_interrupted(socket, pane, 0)
      Tmux.clear_screen(socket, pane)
    end

    %{session | prev_status: nil, prev_output: ""}
  end

  defp wait_interrupted(socket, pane, waited) when waited < 2000 do
    Process.sleep(50)

    unless Tmux.ends_with_prompt?(Tmux.capture(socket, pane)),
      do: wait_interrupted(socket, pane, waited + 50)
  end

  defp wait_interrupted(_socket, _pane, _waited), do: :ok

  ## Secrets

  @env_name ~r/^[a-zA-Z_][a-zA-Z0-9_]*$/

  # _export_envs: the secrets whose names the command mentions (any case),
  # each resolved afresh (`get_secrets_as_env_vars`), exported in a command
  # of their own first. A GateError, or an export of a gate lease that
  # fails, refuses the command (thrown as `{:gate, message}`).
  defp export_envs(ex, pane, session, action, context) do
    if Text.strip(action.command) == "" or action.is_input do
      session
    else
      found =
        case env_vars(action.command, context) do
          {:ok, pairs} -> Enum.filter(pairs, fn {name, _} -> Regex.match?(@env_name, name) end)
          {:error, {:gate, message}} -> throw({:gate, message})
        end

      if found == [] do
        session
      else
        command = Enum.map_join(found, " && ", fn {k, v} -> "export #{k}=#{bash_quote(v)}" end)

        {obs, session} =
          execute(ex, pane, session, %{
            command: command,
            is_input: false,
            timeout: action.timeout,
            reset: false
          })

        if Enum.any?(found, fn {_, v} -> Egress.lease?(v) end) and
             (obs.is_error or obs.exit_code != 0),
           do: throw({:gate, "Could not prepare the credential gate lease."})

        session
      end
    end
  end

  # The conversation's secret sources when it has them (the run's
  # context), else plain `{name, value}` pairs.
  defp env_vars(command, %{sources: sources, conv_dir: dir}),
    do: Registry.env_for(Path.expand(dir), sources, command)

  defp env_vars(command, context) do
    lower = String.downcase(command)

    {:ok,
     Enum.filter(Map.get(context, :secrets, []), fn {name, value} ->
       String.contains?(lower, String.downcase(name)) and value not in [nil, ""]
     end)}
  end

  @doc """
  The values to mask a conversation's output with: those resolved so far,
  after resolving the sources not resolved yet (`mask_secrets_in_output`).
  """
  def mask_values(%{sources: sources, conv_dir: dir}),
    do: Registry.resolve_uncached(Path.expand(dir), sources)

  def mask_values(context), do: Map.get(context, :secrets, [])

  defp bash_quote(value) do
    escaped =
      value
      |> String.replace("\\", "\\\\")
      |> String.replace("'", "\\'")
      |> String.replace("\n", "\\n")
      |> String.replace("\r", "\\r")
      |> String.replace("\t", "\\t")

    "$'" <> escaped <> "'"
  end

  # _mask_observation: an observation with text rebuilt with the masked
  # text and the save directory (the conversation's observations folder).
  defp mask_observation(obs, context) do
    if obs.text != "" do
      %{
        obs
        | text: mask(obs.text, mask_values(context)),
          full_output_save_dir: Path.join(Path.expand(context.conv_dir), "observations")
      }
    else
      obs
    end
  end

  @doc """
  `_mask_occurrences`: every character inside an occurrence of a secret
  value hidden, overlapping occurrences as one `<secret-hidden>`.
  """
  def mask(text, secrets) do
    values = for {_, v} <- secrets, is_binary(v) and v != "", uniq: true, do: v

    spans =
      values
      |> Enum.flat_map(fn value -> occurrences(text, value, 0, []) end)
      |> Enum.sort()

    case spans do
      [] ->
        text

      [{s, e} | rest] ->
        {out, kept, rs, re} =
          Enum.reduce(rest, {[], 0, s, e}, fn {s, e}, {out, kept, rs, re} ->
            if s < re do
              {out, kept, rs, max(re, e)}
            else
              {["<secret-hidden>", binary_part(text, kept, rs - kept) | out], re, s, e}
            end
          end)

        IO.iodata_to_binary(
          Enum.reverse([
            binary_part(text, re, byte_size(text) - re),
            "<secret-hidden>",
            binary_part(text, kept, rs - kept) | out
          ])
        )
    end
  end

  # Every occurrence, overlapping ones included (find from start + 1).
  defp occurrences(text, value, from, acc) do
    case :binary.match(text, value, scope: {from, byte_size(text) - from}) do
      {at, len} ->
        next = at + next_char(text, at)
        acc = [{at, at + len} | acc]
        if next < byte_size(text), do: occurrences(text, value, next, acc), else: acc

      :nomatch ->
        acc
    end
  end

  defp next_char(text, at) do
    <<byte>> = binary_part(text, at, 1)

    cond do
      byte < 0x80 -> 1
      byte >= 0xF0 -> 4
      byte >= 0xE0 -> 3
      true -> 2
    end
  end

  ## A session (TerminalSession over one pane)

  defp new_session(work_dir) do
    %{
      prev_status: nil,
      prev_output: "",
      cwd: Path.expand(work_dir),
      boundary_marker: nil,
      boundary_echo: nil,
      wrapper_echo: nil,
      pending: ""
    }
  end

  defp special_key?(command) do
    command = Text.strip(command)
    String.starts_with?(command, "C-") and Text.cp_length(command) == 3
  end

  # TerminalSession.execute.
  defp execute(ex, pane, session, action) do
    socket = ex.server.socket
    command = Text.strip(action.command)
    is_input = action.is_input
    t = %{socket: socket, pane: pane}

    cond do
      session.prev_status not in @running and command == "" ->
        {observation("No previous running command to retrieve logs from.",
           command: command,
           is_error: true
         ), session}

      session.prev_status not in @running and is_input ->
        {observation("No previous running command to interact with.",
           command: command,
           is_error: true
         ), session}

      length(commands = Bash.split(command)) > 1 ->
        list =
          commands |> Enum.with_index(1) |> Enum.map_join("\n", fn {c, i} -> "(#{i}) #{c}" end)

        {observation(
           "Cannot execute multiple commands at once.\nPlease run each command separately OR chain them into a single command via && or ;\nProvided commands:\n#{list}",
           command: command,
           is_error: true
         ), session}

      true ->
        execute_sent(t, session, action, command, is_input)
    end
  end

  defp execute_sent(t, session, action, command, is_input) do
    initial = Tmux.capture(t.socket, t.pane)
    initial_matches = ps1_matches(initial)
    start = now()

    previous_running =
      session.prev_status in @timeouts and
        not Tmux.ends_with_prompt?(Tmux.capture(t.socket, t.pane))

    {command, is_input} =
      if session.prev_status in @timeouts and not previous_running and is_input,
        do: {"", false},
        else: {command, is_input}

    if previous_running and not is_input and command != "" do
      not_executed(t, session, command, initial, initial_matches)
    else
      session =
        if command != "" and not is_input,
          do: %{session | boundary_marker: nil, boundary_echo: nil, wrapper_echo: nil},
          else: session

      {command_to_send, boundary_command, marker, session} =
        if command != "" and not is_input do
          {boundary_command, marker} =
            if Bash.heredoc_boundary?(command) do
              start_marker = "__OH_COMMAND_FINISHED_#{Tmux.hex32()}_"

              {"(__openhands_status=$?; printf '\\n%s%s%s\\n' '#{start_marker}' \"$__openhands_status\" '__' > /dev/tty; exit \"$__openhands_status\")",
               Regex.compile!(Regex.escape(start_marker) <> "(?<exit_code>\\d+)__")}
            else
              {nil, nil}
            end

          escaped = Bash.escape_special(command)

          session = if marker, do: %{session | boundary_marker: marker}, else: session

          session =
            if boundary_command,
              do: %{session | boundary_echo: boundary_command, wrapper_echo: escaped},
              else: session

          {escaped, boundary_command, marker, session}
        else
          {command, nil, nil, session}
        end

      sent = command != ""

      if sent do
        special = special_key?(command)

        if is_input do
          Tmux.send_keys(t.socket, t.pane, command, not special)
        else
          Tmux.send_keys(t.socket, t.pane, command_to_send, not special)
          if boundary_command, do: Tmux.send_keys(t.socket, t.pane, boundary_command)
        end
      end

      loop = %{
        t: t,
        action: action,
        command: command,
        command_to_send: command_to_send,
        marker: marker,
        sent: sent,
        initial: initial,
        initial_count: length(initial_matches),
        start: start,
        last_output: initial,
        last_change: start
      }

      poll(loop, session)
    end
  end

  defp not_executed(_t, session, command, initial, initial_matches) do
    last = strip_boundary_wrapper(session, initial)
    matches = ps1_matches(last)
    matches = if matches != [], do: matches, else: initial_matches
    raw = combine(last, matches)

    meta = %{
      meta()
      | suffix:
          "\n[Your command \"#{command}\" is NOT executed. The previous command is still running - You CANNOT send new commands until the previous command is completed. By setting `is_input` to `true`, you can interact with the current process: #{@timeout_message}]"
    }

    {output, meta, session} =
      command_output(
        session,
        command,
        raw,
        meta,
        "[Below is the output of the previous command.]\n",
        false
      )

    {observation(truncate(output),
       command: command,
       metadata: meta,
       exit_code: meta.exit_code,
       is_error: true
     ), session}
  end

  defp poll(loop, session) do
    t = loop.t
    output = Tmux.capture(t.socket, t.pane)
    matches = ps1_matches(output)
    changed_since_command = output != loop.initial
    active_marker = loop.marker || session.boundary_marker
    boundary_match = active_marker && Regex.run(active_marker, output, capture: ["exit_code"])
    reached_boundary = active_marker == nil or boundary_match != nil

    loop =
      if output != loop.last_output,
        do: %{loop | last_output: output, last_change: now()},
        else: loop

    prompt_reached =
      length(matches) > loop.initial_count or Tmux.ends_with_prompt?(output)

    elapsed = now() - loop.start

    cond do
      reached_boundary and (not loop.sent or changed_since_command) and
          (prompt_reached or boundary_match != nil) ->
        {completed, boundary_exit} =
          if active_marker != nil do
            exit =
              if not prompt_reached and boundary_match != nil,
                do: String.to_integer(hd(boundary_match))

            {strip_boundary_wrapper(session, output), exit}
          else
            {output, nil}
          end

        completed_command(
          t,
          session,
          loop.command,
          completed,
          ps1_matches(completed),
          boundary_exit
        )

      loop.action.timeout == nil and now() - loop.last_change >= @no_change_timeout ->
        stripped = strip_boundary_wrapper(session, output)

        timed_out(
          session,
          loop.command,
          stripped,
          :no_change_timeout,
          "\n[The command has no new output after #{@no_change_timeout} seconds. #{@timeout_message}]",
          if(loop.marker, do: loop.command_to_send)
        )

      loop.action.timeout != nil and elapsed >= loop.action.timeout ->
        stripped = strip_boundary_wrapper(session, output)

        timed_out(
          session,
          loop.command,
          stripped,
          :hard_timeout,
          "\n[The command timed out after #{py_float(loop.action.timeout)} seconds. #{@timeout_message}]",
          if(loop.marker, do: loop.command_to_send)
        )

      true ->
        sleep = min(@poll_interval, max(@min_poll_interval, elapsed / 4))
        Process.sleep(round(sleep * 1000))
        poll(loop, session)
    end
  end

  defp now, do: System.monotonic_time(:microsecond) / 1_000_000

  # The timeout as Python formats a float field (`1` validates to 1.0).
  defp py_float(value) when is_integer(value), do: "#{value}.0"
  defp py_float(value) when is_float(value), do: PyJSON.encode!(value)

  defp timed_out(session, command, content, status, suffix, echoed) do
    session = %{session | prev_status: status}
    raw = combine(content, ps1_matches(content))
    meta = %{meta() | suffix: suffix}

    {output, meta, session} =
      command_output(
        session,
        echoed || command,
        raw,
        meta,
        "[Below is the output of the previous command.]\n",
        false
      )

    {observation(truncate(output), command: command, metadata: meta, exit_code: meta.exit_code),
     session}
  end

  # _handle_completed_command.
  defp completed_command(t, session, command, content, matches, boundary_exit) do
    special = special_key?(command)

    {meta, raw, session} =
      cond do
        matches == [] and boundary_exit == nil ->
          meta = %{
            meta()
            | exit_code: -1,
              working_dir: session.cwd,
              suffix:
                "\n[The command completed but the exit code could not be determined. Terminal output may have corrupted the PS1 metadata markers.]"
          }

          {meta, content, session}

        boundary_exit != nil ->
          {%{meta() | exit_code: boundary_exit, working_dir: session.cwd},
           combine(content, matches), session}

        true ->
          meta = from_ps1(List.last(matches), content)

          session =
            if meta.working_dir not in [nil, ""] and meta.working_dir != session.cwd,
              do: %{session | cwd: meta.working_dir},
              else: session

          before_last = length(matches) == 1
          raw = combine(content, matches, before_last)

          meta =
            if before_last do
              lines = length(Text.splitlines(raw))

              %{
                meta
                | prefix:
                    "[Previous command outputs are truncated. Showing the last #{lines} lines of the output below.]\n"
              }
            else
              meta
            end

          {meta, raw, session}
      end

    meta =
      if matches == [] and boundary_exit == nil,
        do: meta,
        else: %{
          meta
          | suffix:
              if(special,
                do:
                  "\n[The command completed with exit code #{meta.exit_code}. CTRL+#{command |> String.last() |> String.upcase()} was sent.]",
                else: "\n[The command completed with exit code #{meta.exit_code}.]"
              )
        }

    {output, meta, session} = command_output(session, command, raw, meta, "", true)
    output = truncate(output)
    session = %{session | prev_status: :completed, prev_output: "", pending: ""}
    Tmux.clear_screen(t.socket, t.pane)

    {observation(output, command: command, metadata: meta, exit_code: meta.exit_code), session}
  end

  # _get_command_output: the part already shown dropped (the continuation
  # prefix then set), the echo of the command stripped, terminal queries
  # filtered, trailing whitespace dropped.
  defp command_output(session, command, raw, meta, continue_prefix, final) do
    {output, meta} =
      if session.prev_output != "",
        do: {Text.remove_prefix(raw, session.prev_output), %{meta | prefix: continue_prefix}},
        else: {raw, meta}

    session = %{session | prev_output: raw}
    output = remove_command_prefix(output, command)
    {output, pending} = query_filter(session.pending <> output)

    {output, pending} =
      if final, do: {output <> filter_complete(pending), ""}, else: {output, pending}

    {Text.rstrip(output), meta, %{session | pending: pending}}
  end

  defp truncate(text), do: FileEditor.truncate(text, @max_output, @notice)

  @doc false
  def remove_command_prefix(output, command) do
    stripped = Text.lstrip(output)
    cmd = Text.lstrip(command)

    cond do
      String.starts_with?(stripped, cmd) ->
        stripped |> Text.remove_prefix(cmd) |> Text.lstrip()

      cmd == "" ->
        stripped

      true ->
        out_lines = String.split(stripped, "\n")
        cmd_lines = String.split(cmd, "\n")

        echoed =
          length(out_lines) >= length(cmd_lines) and
            Enum.zip(out_lines, cmd_lines)
            |> Enum.all?(fn {o, c} -> normalize_echo(o) == normalize_echo(c) end)

        if echoed,
          do: out_lines |> Enum.drop(length(cmd_lines)) |> Enum.join("\n") |> Text.lstrip(),
          else: stripped
    end
  end

  defp normalize_echo(line), do: line |> String.replace(~r/[\x00-\x1f\x7f]/, "") |> Text.strip()

  defp strip_boundary_wrapper(session, content) do
    content =
      if session.boundary_marker do
        session.boundary_marker
        |> Regex.replace(content, "")
        |> String.replace("\e[?2004l", "")
        |> String.replace("\e[?2004h", "")
      else
        content
      end

    content =
      if session.boundary_echo not in [nil, ""] do
        target = normalize_echo(session.boundary_echo)

        content
        |> String.replace(session.boundary_echo, "")
        |> Text.splitlines_keepends()
        |> Enum.reject(&(normalize_echo(&1) == target))
        |> Enum.join()
      else
        content
      end

    content =
      if session.wrapper_echo not in [nil, ""],
        do: remove_command_prefix(content, session.wrapper_echo),
        else: content

    content
    |> Text.splitlines_keepends()
    |> Enum.reject(&Regex.match?(@boundary_marker_id, &1))
    |> Enum.join()
  end

  ## PS1 metadata

  defp ps1_matches(content) do
    @ps1_regex
    |> Regex.scan(content, return: :index)
    |> Enum.filter(fn [_, {s, l}] ->
      match?({:ok, _}, PyJSON.decode(Text.strip(binary_part(content, s, l))))
    end)
    |> Enum.map(fn [{s, l}, group] -> %{start: s, end: s + l, group: group} end)
  end

  defp from_ps1(match, content) do
    {s, l} = match.group
    {:ok, json} = PyJSON.decode(binary_part(content, s, l))
    value = fn key -> PyJSON.Object.get(json, key) end

    %{
      meta()
      | exit_code: to_int(value.("exit_code")),
        pid: to_int(value.("pid")),
        username: value.("username"),
        hostname: value.("hostname"),
        working_dir: value.("working_dir"),
        py_interpreter_path: value.("py_interpreter_path")
    }
  end

  # int(float(str(value))), -1 when that fails.
  defp to_int(value) when is_integer(value), do: value
  defp to_int(value) when is_float(value), do: trunc(value)

  defp to_int(value) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {f, ""} -> trunc(f)
      _ -> -1
    end
  end

  defp to_int(_), do: -1

  # _combine_outputs_between_matches (offsets in bytes; the character after
  # a prompt is its newline).
  defp combine(content, matches, before_last \\ false)

  defp combine(content, [match], true), do: binary_part(content, 0, match.start)
  defp combine(content, [match], false), do: after_pos(content, match.end + 1)
  defp combine(content, [], _), do: content

  defp combine(content, matches, _) do
    pairs = Enum.zip(matches, tl(matches))

    middle =
      Enum.map_join(pairs, fn {a, b} ->
        from = a.end + 1
        segment = if b.start > from, do: binary_part(content, from, b.start - from), else: ""
        segment <> "\n"
      end)

    middle <> after_pos(content, List.last(matches).end + 1)
  end

  defp after_pos(content, from) when from >= byte_size(content), do: ""
  defp after_pos(content, from), do: binary_part(content, from, byte_size(content) - from)

  ## The terminal-query filter (TerminalQueryFilter)

  @incomplete ~r/(?:\x1b$|\x1b\[[0-9;>]*$|\x1b\][^\x07]*$|\x1bP(?:[^\x1b]|\x1b(?!\\))*$)/s
  @queries [
    ~r/\x1b\[6n/,
    ~r/\x1b\]\d+(?:;[^;\x07\x1b]*)?;\?(?:\x07|\x1b\\)/,
    ~r/\x1b\[0?c/,
    ~r/\x1b\[>0?c/,
    ~r/\x1bP\$q[^\x1b]*\x1b\\/
  ]

  defp query_filter(text) do
    {text, pending} =
      case Regex.run(@incomplete, text, return: :index) do
        [{at, _}] -> {binary_part(text, 0, at), binary_part(text, at, byte_size(text) - at)}
        nil -> {text, ""}
      end

    {filter_complete(text), pending}
  end

  defp filter_complete(text), do: Enum.reduce(@queries, text, &Regex.replace(&1, &2, ""))

  ## Observations

  defp meta do
    %{
      exit_code: -1,
      pid: -1,
      username: nil,
      hostname: nil,
      working_dir: nil,
      py_interpreter_path: nil,
      prefix: "",
      suffix: ""
    }
  end

  defp observation(text, opts) do
    %{
      text: text,
      is_error: Keyword.get(opts, :is_error, false),
      command: Keyword.get(opts, :command),
      exit_code: Keyword.get(opts, :exit_code),
      metadata: Keyword.get(opts, :metadata, meta()),
      full_output_save_dir: nil,
      __terminal__: true
    }
  end

  @doc """
  The `TerminalObservation` dump of an observation from `run/2`, as an
  event file holds it (no `None` fields).
  """
  def dump(%{__terminal__: true} = obs) do
    m = obs.metadata

    metadata =
      [exit_code: m.exit_code, pid: m.pid] ++
        drop_nil(
          username: m.username,
          hostname: m.hostname,
          working_dir: m.working_dir,
          py_interpreter_path: m.py_interpreter_path
        ) ++ [prefix: m.prefix, suffix: m.suffix]

    PyJSON.object(
      [
        content: [PyJSON.object(cache_prompt: false, type: "text", text: obs.text)],
        is_error: obs.is_error
      ] ++
        drop_nil(command: obs.command, exit_code: obs.exit_code) ++
        [timeout: false, metadata: PyJSON.object(metadata)] ++
        drop_nil(full_output_save_dir: obs.full_output_save_dir) ++
        [kind: "TerminalObservation"]
    )
  end

  defp drop_nil(pairs), do: Enum.reject(pairs, fn {_, v} -> is_nil(v) end)

  @doc """
  `TerminalObservation.to_llm_content`: the error header (when an error),
  then the output with the prompt's prefix and suffix, the working
  directory, the interpreter and the exit code, cut to 30,000 characters
  with the full text saved under `full_output_save_dir`
  (`terminal_output_<sha256[:8]>.txt`, written once).
  """
  def llm_content(%PyJSON.Object{} = observation) do
    get = &PyJSON.Object.get(observation, &1)
    meta = get.("metadata") || %PyJSON.Object{}
    m = &PyJSON.Object.get(meta, &1)
    text = Enum.map_join(get.("content") || [], &(PyJSON.Object.get(&1, "text") || ""))

    ret = (m.("prefix") || "") <> text <> (m.("suffix") || "")

    ret =
      if m.("working_dir") not in [nil, ""],
        do: ret <> "\n[Current working directory: #{m.("working_dir")}]",
        else: ret

    ret =
      if m.("py_interpreter_path") not in [nil, ""],
        do: ret <> "\n[Python interpreter: #{m.("py_interpreter_path")}]",
        else: ret

    exit_code = if PyJSON.Object.has_key?(meta, "exit_code"), do: m.("exit_code"), else: -1

    ret =
      if exit_code != -1, do: ret <> "\n[Command finished with exit code #{exit_code}]", else: ret

    header = if get.("is_error") == true, do: [@error_header], else: []
    header ++ [maybe_truncate(ret, @max_output, get.("full_output_save_dir"), "terminal")]
  end

  @doc "`maybe_truncate` with a save directory."
  def maybe_truncate(content, limit, save_dir, prefix) do
    length = Text.cp_length(content)

    cond do
      length <= limit ->
        content

      save_dir in [nil, ""] ->
        FileEditor.truncate(content, limit, @notice)

      true ->
        available = limit - Text.cp_length(@notice)
        proposed_head = div(available, 2) + rem(available, 2)

        notice =
          case save_full(content, save_dir, prefix) do
            nil ->
              @notice

            path ->
              lines = content |> Text.cp_slice(0, proposed_head) |> Text.splitlines() |> length()

              "<response clipped><NOTE>Due to the max output limit, only part of the full response has been shown to you. The complete output has been saved to #{path} - you can use other tools to view the full content (truncated part starts around line #{lines + 1}).</NOTE>"
          end

        notice_length = Text.cp_length(notice)

        if notice_length >= limit do
          Text.cp_slice(notice, 0, limit)
        else
          remaining = limit - notice_length
          head = min(proposed_head, remaining)
          tail = remaining - head

          Text.cp_slice(content, 0, head) <>
            notice <> if(tail > 0, do: Text.cp_slice(content, length - tail, tail), else: "")
        end
    end
  end

  defp save_full(content, dir, prefix) do
    hash = :crypto.hash(:sha256, content) |> Base.encode16(case: :lower) |> binary_part(0, 8)
    path = Path.join(dir, "#{prefix}_output_#{hash}.txt")

    with :ok <- File.mkdir_p(dir),
         :ok <- if(File.exists?(path), do: :ok, else: File.write(path, content)) do
      path
    else
      _ -> nil
    end
  end

  @doc "Close a conversation's terminal (its tmux server killed)."
  def close(conv_dir), do: Sessions.close(Path.expand(conv_dir))
end
