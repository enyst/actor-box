defmodule ActorBox.Tools.Terminal.Bash do
  @moduledoc """
  What the SDK's terminal asks of a command before sending it
  (`openhands.tools.terminal.utils.command`): `split/1`
  (`split_bash_commands`: top-level statements on separate lines are
  refused as several commands, a completed heredoc excepted),
  `escape_special/1` (`escape_bash_special_chars`: an unquoted `\\;`,
  `\\&`, `\\|`, `\\<` or `\\>` gets its backslash doubled) and
  `heredoc_boundary?/1` (`needs_heredoc_completion_boundary`: a heredoc
  that ends a statement with more input after it).

  Python reads the command with tree-sitter-bash; this is a scanner for
  the same structure: words and operators, quotes (`'…'`, `"…"`, `$'…'`,
  `$"…"`), substitutions (`$(…)`, `` `…` ``, `$((…))`), expansions
  (`${…}`, `$name`), comments, line continuations, heredocs (`<<`, `<<-`,
  quoted delimiters) and the compound commands whose newlines do not end
  a statement (`if`…`fi`, `case`…`esac`, loops to `done`, `{ … }`,
  `( … )`), and function definitions (`name()`, `function name`), whose
  body may come on a later line (a group, a subshell, `[[ … ]]`, `(( … ))`
  or an `if`, as tree-sitter-bash reads them). Input it cannot read (an
  unclosed quote, substitution, group or heredoc, a stray closer, a
  dangling operator, a function header without a body it takes) counts as
  a parse error, where Python's helpers fall back as they do on
  tree-sitter's errors. tree-sitter reports errors for more than this
  (`echo f()`, say; the test fixture `terminal_bash_cases.json` pins the
  cases checked against it).
  """

  alias ActorBox.Tools.Terminal.Text

  @doc "`split_bash_commands`."
  def split(commands) do
    if Text.strip(commands) == "" do
      [""]
    else
      case parse(commands) do
        {:error, _} ->
          [commands]

        {:ok, %{statements: []}} ->
          [commands]

        {:ok, %{statements: statements}} ->
          boundaries =
            statements
            |> Enum.zip(tl(statements))
            |> Enum.flat_map(fn {cur, nxt} ->
              between = binary_part(commands, cur.end, nxt.start - cur.end)

              if String.contains?(between, "\n") and not cur.heredoc_end,
                do: [nxt.start],
                else: []
            end)

          cuts = [hd(statements).start | boundaries] ++ [byte_size(commands)]

          cuts
          |> Enum.zip(tl(cuts))
          |> Enum.map(fn {a, b} -> commands |> binary_part(a, b - a) |> Text.rstrip() end)
      end
    end
  end

  @doc "`needs_heredoc_completion_boundary`."
  def heredoc_boundary?(commands) do
    case parse(commands) do
      {:error, info} ->
        info.heredoc and info.heredoc_closed

      {:ok, %{statements: statements}} ->
        statements
        |> Enum.zip(Enum.drop(statements, 1))
        |> Enum.any?(fn {cur, nxt} ->
          cur.heredoc_end and
            String.contains?(binary_part(commands, cur.end, nxt.start - cur.end), "\n")
        end)
    end
  end

  @doc "`escape_bash_special_chars`."
  def escape_special(command) do
    if Text.strip(command) == "" do
      ""
    else
      case parse(command) do
        {:error, _} ->
          command

        {:ok, %{preserved: preserved}} ->
          {out, cursor} =
            preserved
            |> Enum.sort()
            |> Enum.reduce({[], 0}, fn {s, e}, {out, cursor} ->
              if s < cursor do
                {out, max(cursor, e)}
              else
                {[
                   binary_part(command, s, e - s),
                   escape(binary_part(command, cursor, s - cursor)) | out
                 ], e}
              end
            end)

          rest = escape(binary_part(command, cursor, byte_size(command) - cursor))
          IO.iodata_to_binary(Enum.reverse([rest | out]))
      end
    end
  end

  defp escape(text), do: Regex.replace(~r/\\([;&|<>])/, text, "\\\\\\\\\\1")

  ## The scanner

  # State: the source, the position, the stack of expected closers, the
  # statement in progress (start, end of its last token, whether that token
  # is a heredoc terminator), whether the next word is in command position,
  # whether an operator waits for more (`&&`, `|`), whether a function
  # header (`name()`, `function name`) waits for its body, the heredocs waiting for
  # their bodies, the statements found and the preserved regions.
  defmodule S do
    @moduledoc false
    defstruct src: "",
              i: 0,
              stack: [],
              start: nil,
              last: nil,
              last_heredoc: false,
              command_pos: true,
              dangling: false,
              fn_body: false,
              pending: [],
              statements: [],
              preserved: [],
              heredoc: false,
              heredoc_closed: false
  end

  @doc false
  def parse(src) do
    state = scan(%S{src: src})

    cond do
      state == :error -> {:error, %{heredoc: false, heredoc_closed: false}}
      match?({:error, _}, state) -> state
      true -> {:ok, %{statements: Enum.reverse(state.statements), preserved: state.preserved}}
    end
  catch
    {:parse_error, %S{} = state} ->
      {:error, %{heredoc: state.heredoc, heredoc_closed: state.heredoc_closed}}
  end

  defp fail(state), do: throw({:parse_error, state})

  defp at(%S{src: src}, i) when i < byte_size(src), do: :binary.at(src, i)
  defp at(_, _), do: nil

  defp peek(state, offset \\ 0), do: at(state, state.i + offset)

  defp starts?(%S{src: src, i: i}, text) do
    n = byte_size(text)
    i + n <= byte_size(src) and binary_part(src, i, n) == text
  end

  defp scan(%S{} = state) do
    c = peek(state)

    cond do
      c == nil ->
        finish(state)

      c in [?\s, ?\t] ->
        scan(%{state | i: state.i + 1})

      c == ?\\ and peek(state, 1) == ?\n ->
        scan(%{state | i: state.i + 2})

      c == ?\n ->
        newline(state)

      c == ?# ->
        comment(state)

      true ->
        case operator(state) do
          nil -> scan(word(state))
          {op, len} -> scan(apply_operator(state, op, len))
        end
    end
  end

  defp finish(state) do
    if state.stack != [] or state.dangling or state.fn_body or state.pending != [] do
      fail(state)
    else
      end_statement(state)
    end
  end

  defp comment(state) do
    stop =
      case :binary.match(state.src, "\n", scope: {state.i, byte_size(state.src) - state.i}) do
        {at, _} -> at
        :nomatch -> byte_size(state.src)
      end

    scan(%{state | i: stop, preserved: [{state.i, stop} | state.preserved]})
  end

  defp newline(state) do
    state = %{state | i: state.i + 1}
    state = bodies(state)

    cond do
      state.dangling or state.fn_body or state.stack != [] ->
        scan(%{state | command_pos: true})

      true ->
        scan(%{end_statement(state) | command_pos: true})
    end
  end

  # The bodies of the heredocs opened on the line just ended.
  defp bodies(%S{pending: []} = state), do: state

  defp bodies(%S{pending: pending} = state) do
    state =
      Enum.reduce(Enum.reverse(pending), %{state | pending: []}, fn {delimiter, strip_tabs},
                                                                    state ->
        body(state, delimiter, strip_tabs, state.i)
      end)

    # The newline after the last terminator ends the statement as any
    # newline does: leave it to be scanned.
    if state.i > 0 and at(state, state.i - 1) == ?\n,
      do: %{state | i: state.i - 1},
      else: state
  end

  defp body(state, delimiter, strip_tabs, body_start) do
    src = state.src

    if state.i >= byte_size(src) do
      fail(%{state | heredoc_closed: false})
    else
      {line, next} =
        case :binary.match(src, "\n", scope: {state.i, byte_size(src) - state.i}) do
          {at, _} -> {binary_part(src, state.i, at - state.i), at + 1}
          :nomatch -> {binary_part(src, state.i, byte_size(src) - state.i), byte_size(src)}
        end

      candidate = if strip_tabs, do: String.trim_leading(line, "\t"), else: line

      if candidate == delimiter do
        word_end = state.i + byte_size(line)

        %{
          state
          | i: next,
            preserved: [{body_start, state.i} | state.preserved],
            start: state.start || body_start,
            last: word_end,
            last_heredoc: true,
            heredoc_closed: true
        }
      else
        body(%{state | i: next}, delimiter, strip_tabs, body_start)
      end
    end
  end

  defp end_statement(%S{start: nil} = state), do: state

  defp end_statement(state) do
    statement = %{start: state.start, end: state.last, heredoc_end: state.last_heredoc}

    %{
      state
      | statements: [statement | state.statements],
        start: nil,
        last: nil,
        last_heredoc: false
    }
  end

  @operators [
    ";;",
    "&>>",
    "&>",
    "&&",
    "||",
    "|&",
    "<<-",
    "<<<",
    "<<",
    "<&",
    ">&",
    ">>",
    "<>",
    ">|",
    ";",
    "&",
    "|",
    "<",
    ">",
    "(",
    ")"
  ]

  defp operator(state) do
    Enum.find_value(@operators, fn op ->
      if starts?(state, op), do: {op, byte_size(op)}
    end)
  end

  # A function's body may be a subshell (`(…)`, `((…))`), nothing else
  # tree-sitter-bash reads as one is an operator.
  defp apply_operator(%S{fn_body: true} = state, op, len) do
    if op == "(",
      do: apply_operator(%{state | fn_body: false}, op, len),
      else: fail(state)
  end

  defp apply_operator(state, op, len) do
    pos = state.i
    state = %{state | i: pos + len}

    case op do
      op when op in [";", "&"] ->
        cond do
          state.start == nil -> fail(state)
          state.stack == [] -> %{end_statement(state) | command_pos: true, dangling: false}
          true -> %{state | command_pos: true, dangling: false}
        end

      ";;" ->
        if List.first(state.stack) == "esac",
          do: %{state | command_pos: true, dangling: false},
          else: fail(state)

      op when op in ["&&", "||", "|", "|&"] ->
        if state.start == nil, do: fail(state)
        %{state | command_pos: true, dangling: true}

      "(" ->
        state = touch(state, pos, pos + 1)
        %{state | stack: [")" | state.stack], command_pos: true, dangling: false}

      ")" ->
        case state.stack do
          [")" | rest] ->
            touch(%{state | stack: rest, command_pos: false}, pos, pos + 1)

          ["esac" | _] ->
            %{state | command_pos: true}

          _ ->
            fail(state)
        end

      op when op in ["<<", "<<-"] ->
        heredoc_start(touch(state, pos, pos + len), op == "<<-")

      _ ->
        touch(%{state | dangling: false}, pos, pos + len)
    end
  end

  defp touch(state, from, to) do
    %{state | start: state.start || from, last: to, last_heredoc: false, dangling: false}
  end

  defp heredoc_start(state, strip_tabs) do
    state = skip_blanks(state)
    from = state.i
    state = word_chars(state)

    if state.i == from, do: fail(state)

    delimiter =
      binary_part(state.src, from, state.i - from)
      |> String.replace(["'", "\""], "")
      |> String.replace("\\", "")

    %{
      touch(state, from, state.i)
      | pending: [{delimiter, strip_tabs} | state.pending],
        heredoc: true,
        command_pos: false
    }
  end

  defp skip_blanks(state) do
    if peek(state) in [?\s, ?\t], do: skip_blanks(%{state | i: state.i + 1}), else: state
  end

  @reserved_open %{
    "if" => "fi",
    "case" => "esac",
    "for" => "done",
    "while" => "done",
    "until" => "done",
    "select" => "done",
    "{" => "}"
  }
  @after_reserved ~w(if then else elif do while until { ! time)

  # The bodies tree-sitter-bash takes for a function definition: a group,
  # a test command or an `if` (a subshell is an operator); a loop or a
  # `case` there is a parse error.
  @function_bodies ~w({ [[ if)
  @assignment ~r/\A[A-Za-z_][A-Za-z0-9_]*(\[[^\]]*\])?\+?=/

  defp word(state) do
    from = state.i
    state = word_chars(state)
    text = binary_part(state.src, from, state.i - from)

    if state.fn_body and text not in @function_bodies, do: fail(state)
    state = %{state | fn_body: false}
    assignment = Regex.run(@assignment, text)

    cond do
      state.command_pos and text == "function" ->
        function_keyword(touch(state, from, state.i))

      # `name=value(`: tree-sitter-bash's error; `name=(` is an array.
      assignment != nil and peek(state) == ?( and hd(assignment) != text ->
        fail(state)

      state.command_pos and assignment == nil and not Map.has_key?(@reserved_open, text) and
        text not in ["fi", "esac", "done", "}"] and function_parens(state) != nil ->
        function_header(touch(state, from, state.i), function_parens(state))

      state.command_pos and Map.has_key?(@reserved_open, text) ->
        state = touch(state, from, state.i)
        %{state | stack: [@reserved_open[text] | state.stack], command_pos: true}

      state.command_pos and text in ["fi", "esac", "done", "}"] ->
        case state.stack do
          [^text | rest] -> touch(%{state | stack: rest, command_pos: false}, from, state.i)
          _ -> fail(state)
        end

      state.command_pos and text in @after_reserved ->
        %{touch(state, from, state.i) | command_pos: true}

      List.first(state.stack) == "done" and text in ["in"] ->
        %{touch(state, from, state.i) | command_pos: false}

      true ->
        %{touch(state, from, state.i) | command_pos: false}
    end
  end

  # `function name`, its `()` optional: a function header.
  defp function_keyword(state) do
    state = skip_blanks(state)
    from = state.i
    state = word_chars(state)
    if state.i == from, do: fail(state)

    # tree-sitter-bash ends the name at a `{` (`function f{ :; }`).
    state =
      case :binary.match(state.src, "{", scope: {from, state.i - from}) do
        {at, _} when at > from -> %{state | i: at}
        _ -> state
      end

    state = touch(state, from, state.i)

    case function_parens(state) do
      nil -> %{state | fn_body: true, command_pos: true}
      stop -> function_header(state, stop)
    end
  end

  # After a name: `(`, `)` (blanks allowed around them): where the `)` ends.
  defp function_parens(state) do
    state = skip_blanks(state)

    if peek(state) == ?( do
      state = skip_blanks(%{state | i: state.i + 1})
      if peek(state) == ?), do: state.i + 1
    end
  end

  # The header read to its `)`: its body comes next, newlines and comments
  # before it allowed.
  defp function_header(state, stop) do
    %{touch(state, stop - 1, stop) | i: stop, fn_body: true, command_pos: true}
  end

  # The characters of one word: up to a blank, a newline or an operator,
  # through quotes, substitutions and expansions.
  defp word_chars(state) do
    c = peek(state)

    cond do
      c == nil or c in [?\s, ?\t, ?\n, ?;, ?&, ?|, ?<, ?>, ?(, ?)] ->
        state

      c == ?\\ ->
        if peek(state, 1) == nil, do: fail(state)
        word_chars(%{state | i: state.i + 2})

      c == ?' ->
        word_chars(single_quoted(state, state.i, state.i + 1))

      c == ?" ->
        word_chars(double_quoted(state, state.i))

      c == ?` ->
        word_chars(backticks(state, state.i))

      c == ?$ ->
        word_chars(dollar(state))

      true ->
        word_chars(%{state | i: state.i + 1})
    end
  end

  defp preserve(state, from, to), do: %{state | i: to, preserved: [{from, to} | state.preserved]}

  defp single_quoted(state, from, i) do
    case :binary.match(state.src, "'", scope: {i, byte_size(state.src) - i}) do
      {at, _} -> preserve(state, from, at + 1)
      :nomatch -> fail(state)
    end
  end

  defp ansi_c(state, from, i) do
    case at(state, i) do
      nil -> fail(state)
      ?\\ -> ansi_c(state, from, i + 2)
      ?' -> preserve(state, from, i + 1)
      _ -> ansi_c(state, from, i + 1)
    end
  end

  defp double_quoted(state, from), do: double_quoted_body(%{state | i: from + 1}, from)

  defp double_quoted_body(state, from) do
    case peek(state) do
      nil ->
        fail(state)

      ?\\ ->
        double_quoted_body(%{state | i: state.i + 2}, from)

      ?" ->
        preserve(state, from, state.i + 1)

      ?` ->
        double_quoted_body(backticks(state, state.i), from)

      ?$ ->
        double_quoted_body(dollar(state), from)

      _ ->
        double_quoted_body(%{state | i: state.i + 1}, from)
    end
  end

  defp backticks(state, from), do: backticks_body(state, from, from + 1)

  defp backticks_body(state, from, i) do
    case at(state, i) do
      nil -> fail(state)
      ?\\ -> backticks_body(state, from, i + 2)
      ?` -> preserve(state, from, i + 1)
      _ -> backticks_body(state, from, i + 1)
    end
  end

  defp dollar(state) do
    from = state.i

    cond do
      starts?(state, "$((") ->
        nested(state, from, from + 3, [")", ")"])

      starts?(state, "$(") ->
        nested(state, from, from + 2, [")"])

      starts?(state, "${") ->
        nested(state, from, from + 2, ["}"])

      starts?(state, "$'") ->
        ansi_c(state, from, from + 2)

      starts?(state, "$\"") ->
        double_quoted(state, from + 1) |> then(&%{&1 | preserved: [{from, &1.i} | &1.preserved]})

      true ->
        case at(state, from + 1) do
          c when c in ?a..?z or c in ?A..?Z or c == ?_ ->
            preserve(state, from, name_end(state, from + 1))

          c when c in ?0..?9 or c in [?@, ?*, ?#, ??, ?-, ?$, ?!] ->
            preserve(state, from, from + 2)

          _ ->
            %{state | i: from + 1}
        end
    end
  end

  defp name_end(state, i) do
    case at(state, i) do
      c when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c == ?_ -> name_end(state, i + 1)
      _ -> i
    end
  end

  # A substitution or expansion: to the matching closer, through quotes and
  # nested groups.
  defp nested(state, from, i, closers) do
    case nested_end(state, i, closers) do
      nil -> fail(state)
      stop -> preserve(state, from, stop)
    end
  end

  defp nested_end(_state, i, []), do: i

  defp nested_end(state, i, [closer | rest] = closers) do
    case at(state, i) do
      nil ->
        nil

      ?\\ ->
        nested_end(state, i + 2, closers)

      ?' ->
        case :binary.match(state.src, "'", scope: {i + 1, byte_size(state.src) - i - 1}) do
          {at, _} -> nested_end(state, at + 1, closers)
          :nomatch -> nil
        end

      ?" ->
        sub = double_quoted(%{state | preserved: []}, i)
        nested_end(state, sub.i, closers)

      ?` ->
        sub = backticks(%{state | preserved: []}, i)
        nested_end(state, sub.i, closers)

      ?( ->
        nested_end(state, i + 1, [")" | closers])

      ?{ when closer == "}" ->
        nested_end(state, i + 1, ["}" | closers])

      c ->
        if <<c>> == closer,
          do: nested_end(state, i + 1, rest),
          else: nested_end(state, i + 1, closers)
    end
  catch
    {:parse_error, _} -> nil
  end
end
