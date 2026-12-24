defmodule ActorBox.Skills.YAML do
  @moduledoc """
  `yaml.load(text, Loader=CSafeLoader)` (PyYAML over libyaml, YAML 1.1) for
  the YAML that skill frontmatter uses, as python-frontmatter calls it.

  Block mappings and sequences (with indentless sequences under a key),
  flow collections, plain, single- and double-quoted scalars (folded over
  lines, every escape), literal and folded block scalars with chomping and
  indentation indicators, comments, anchors and aliases, merge keys (`<<`)
  and the standard `!!` tags of scalars, sequences and mappings. Plain
  scalars resolve as PyYAML's `Resolver` does (YAML 1.1: `yes`/`on`/`off`
  booleans, `0b`/`0x`/octal/sexagesimal ints with `_`, floats whose
  exponent needs a sign, `~`/`null`, dates and timestamps) and construct as
  `SafeConstructor` does.

  Values: strings, integers, floats (`:nan`, `:inf`, `:neg_inf` for the
  specials), booleans, `nil`, lists, `PyJSON.Object`s (keys of any of these
  types, Python's dict order: a repeated key keeps its first place and its
  last value) and `{:date, y, m, d}` / `{:datetime, y, m, d, h, mi, s, us,
  tz}` (`tz` an offset in seconds or `nil`). `py_str/1` and `py_repr/1` are
  Python's `str()` and `repr()` of them.

  Refused as errors, where PyYAML loads them: complex keys (`? `), empty
  keys, `!!binary`, `!!set`, `!!omap`, `!!pairs`, directives and document
  markers inside the frontmatter, and line breaks other than `\\n`.
  """

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Validators

  @doc "Parse one YAML document: `{:ok, value}` or `{:error, message}`."
  def load(text) when is_binary(text) do
    st = %{s: text, anchors: %{}}

    try do
      {pos, st} = start(st)

      if pos >= byte_size(text) do
        {:ok, nil}
      else
        {value, pos, _st} = node_at(st, pos, -1, :top)
        pos = skip_blank(st, pos)
        pos = if doc_end?(st, pos), do: skip_blank(st, pos + 3), else: pos

        if pos < byte_size(text),
          do: fail(st, pos, "expected '<document start>', but found another token"),
          else: {:ok, value}
      end
    catch
      {:yaml_error, message} -> {:error, message}
    end
  end

  defp start(st) do
    pos = skip_blank(st, 0)

    cond do
      byte(st, pos) == ?% ->
        fail(st, pos, "directives are not supported")

      col(st, pos) == 0 and marker?(st, pos) and byte(st, pos) == ?- ->
        {skip_blank(st, pos + 3, false), st}

      doc_end?(st, pos) ->
        {byte_size(st.s), st}

      true ->
        {pos, st}
    end
  end

  defp doc_end?(st, pos), do: byte(st, pos) == ?. and col(st, pos) == 0 and marker?(st, pos)

  defp marker?(st, pos) do
    rest = binary_part(st.s, pos, byte_size(st.s) - pos)
    (String.starts_with?(rest, "---") or String.starts_with?(rest, "...")) and blank?(st, pos + 3)
  end

  ## Characters

  defp byte(%{s: s}, pos) when pos >= 0 and pos < byte_size(s), do: :binary.at(s, pos)
  defp byte(_, _), do: nil

  defp blank?(st, pos), do: byte(st, pos) in [nil, ?\s, ?\t, ?\n]

  defp col(%{s: s}, pos) do
    case :binary.matches(binary_part(s, 0, pos), "\n") do
      [] -> pos
      matches -> pos - (matches |> List.last() |> elem(0)) - 1
    end
  end

  defp line_start?(st, pos) do
    start = pos - col(st, pos)
    binary_part(st.s, start, pos - start) |> String.trim_leading(" ") == ""
  end

  defp fail(st, pos, message) do
    line =
      (binary_part(st.s, 0, min(pos, byte_size(st.s))) |> :binary.matches("\n") |> length()) + 1

    throw(
      {:yaml_error,
       "#{message}\n  in \"<unicode string>\", line #{line}, column #{col(st, min(pos, byte_size(st.s))) + 1}"}
    )
  end

  # Spaces, comments and line breaks before the next token. As libyaml, a
  # tab separates tokens only where a simple key cannot start: in block
  # context not on a line before its first token (nor after `- `).
  defp skip_blank(st, pos), do: skip_blank(st, pos, not line_start?(st, pos))

  defp skip_blank(st, pos, tabs_ok) do
    case byte(st, pos) do
      ?\s -> skip_blank(st, pos + 1, tabs_ok)
      ?\t when tabs_ok -> skip_blank(st, pos + 1, tabs_ok)
      ?\t -> fail(st, pos, "found character that cannot start any token")
      ?# -> skip_blank(st, line_end(st, pos), tabs_ok)
      ?\n -> skip_blank(st, pos + 1, false)
      _ -> pos
    end
  end

  defp line_end(st, pos) do
    case :binary.match(st.s, "\n", scope: {pos, byte_size(st.s) - pos}) do
      {i, _} -> i
      :nomatch -> byte_size(st.s)
    end
  end

  defp skip_inline(st, pos) do
    if byte(st, pos) in [?\s, ?\t], do: skip_inline(st, pos + 1), else: pos
  end

  ## Block nodes

  # The node after an indicator (`:` or `-`) or at the document's start,
  # inside a block collection at column `indent`.
  defp block_value(st, pos, indent, kind) do
    inline = skip_inline(st, pos)

    if kind == :seq_item and :binary.match(binary_part(st.s, pos, inline - pos), "\t") != :nomatch,
      do: fail(st, pos, "found character that cannot start any token")

    if byte(st, inline) in [nil, ?\n, ?#] do
      next = skip_blank(st, inline)

      cond do
        byte(st, next) == nil ->
          {nil, next, st}

        col(st, next) > indent ->
          node_at(st, next, indent, :line)

        kind == :map_value and col(st, next) == indent and byte(st, next) == ?- and
            blank?(st, next + 1) ->
          block_seq(st, next, indent)

        true ->
          {nil, next, st}
      end
    else
      node_at(st, inline, indent, kind)
    end
  end

  # A node whose first token is at `pos`. `kind` is `:line` (first on its
  # line), `:top`, `:seq_item` (after `- `, where a compact sequence or
  # mapping may start) or `:map_value` (after `key: `).
  defp node_at(st, pos, indent, kind) do
    case properties(st, pos) do
      {nil, nil, ^pos} ->
        bare_node(st, pos, indent, kind)

      {anchor, tag, after_props} ->
        inline = skip_inline(st, after_props)

        {value, next, st} =
          if byte(st, inline) in [nil, ?\n, ?#] do
            next = skip_blank(st, inline)

            cond do
              byte(st, next) != nil and col(st, next) > indent ->
                node_at_tagged(st, next, indent, :line, tag)

              kind == :map_value and byte(st, next) == ?- and blank?(st, next + 1) and
                  col(st, next) == indent ->
                {value, next, st} = block_seq(st, next, indent)
                {apply_tag(st, pos, tag, {:seq, value}), next, st}

              true ->
                {apply_tag(st, pos, tag, {:scalar, :plain, ""}), next, st}
            end
          else
            if simple_key_ahead?(st, inline),
              do: fail(st, pos, "properties before a mapping key are not supported")

            node_at_tagged(st, inline, indent, kind, tag)
          end

        {value, next, put_anchor(st, anchor, value)}
    end
  end

  defp node_at_tagged(st, pos, indent, kind, nil), do: bare_node(st, pos, indent, kind)

  defp node_at_tagged(st, pos, indent, kind, tag) do
    {raw, next, st} = raw_node(st, pos, indent, kind)
    {apply_tag(st, pos, tag, raw), next, st}
  end

  defp put_anchor(st, nil, _value), do: st
  defp put_anchor(st, anchor, value), do: %{st | anchors: Map.put(st.anchors, anchor, value)}

  defp simple_key_ahead?(st, pos) do
    case byte(st, pos) do
      c when c in [?", ?'] ->
        try do
          {_, after_q} = quoted(st, pos, c)
          after_q = skip_inline(st, after_q)
          byte(st, after_q) == ?: and blank?(st, after_q + 1)
        catch
          {:yaml_error, _} -> false
        end

      c when c in [?[, ?{, ?|, ?>, ?*, ?&, ?!, ?-] ->
        false

      _ ->
        {_, stop, reason} = plain_line(st, pos, :block)
        reason == :colon and stop > pos
    end
  end

  defp bare_node(st, pos, indent, kind) do
    {raw, next, st} = raw_node(st, pos, indent, kind)
    {construct(st, pos, raw), next, st}
  end

  # The node before tags apply: `{:scalar, style, text}`, `{:seq, list}`,
  # `{:map, pairs}` or `{:value, constructed}` (an alias).
  defp raw_node(st, pos, indent, kind) do
    c = byte(st, pos)

    cond do
      c == ?- and blank?(st, pos + 1) ->
        if kind == :map_value,
          do: fail(st, pos, "block sequence entries are not allowed here")

        {value, next, st} = block_seq(st, pos, col(st, pos))
        {{:value, value}, next, st}

      c in [?|, ?>] ->
        {text, next} = block_scalar(st, pos, indent)
        {{:scalar, :block, text}, next, st}

      c in [?[, ?{] ->
        {value, next, st} = flow_node(st, pos)
        after_node = skip_inline(st, next)

        if byte(st, after_node) == ?: and blank?(st, after_node + 1),
          do: fail(st, pos, "found unhashable key")

        {{:value, value}, next, st}

      c == ?* ->
        {value, next} = yaml_alias(st, pos)
        after_node = skip_inline(st, next)

        if byte(st, after_node) == ?: and blank?(st, after_node + 1),
          do: fail(st, pos, "aliases as mapping keys are not supported")

        {{:value, value}, next, st}

      c == ?? and blank?(st, pos + 1) ->
        fail(st, pos, "complex mapping keys are not supported")

      c == ?: and blank?(st, pos + 1) ->
        fail(st, pos, "empty mapping keys are not supported")

      c in [?", ?'] ->
        {text, next} = quoted(st, pos, c)
        after_q = skip_inline(st, next)

        if byte(st, after_q) == ?: and blank?(st, after_q + 1) do
          key_node(st, pos, {:scalar, :quoted, text}, after_q + 1, indent, kind)
        else
          {{:scalar, :quoted, text}, next, st}
        end

      c in [?@, ?`, ?%, ?\t, ?,, ?], ?}, ?#] ->
        fail(st, pos, "found character that cannot start any token")

      true ->
        case plain_line(st, pos, :block) do
          {text, stop, :colon} ->
            key_node(st, pos, {:scalar, :plain, text}, stop + 1, indent, kind)

          _ ->
            {text, next} = plain_scalar(st, pos, indent, :block)
            {{:scalar, :plain, text}, next, st}
        end
    end
  end

  defp key_node(st, pos, key, after_colon, _indent, kind) do
    if kind == :map_value, do: fail(st, pos, "mapping values are not allowed here")
    {value, next, st} = block_map(st, pos, col(st, pos), construct_key(st, pos, key), after_colon)
    {{:value, value}, next, st}
  end

  defp block_map(st, pos, c, first_key, after_colon) do
    {pairs, next, st} = map_entries(st, c, [{first_key, pos, after_colon}], [])
    {build_map(st, pos, pairs), next, st}
  end

  defp map_entries(st, c, [{key, key_pos, after_colon}], acc) do
    {value, next, st} = block_value(st, after_colon, c, :map_value)
    next = skip_blank(st, next)
    acc = [{key, value, key_pos} | acc]

    cond do
      byte(st, next) == nil or col(st, next) < c or doc_end?(st, next) ->
        {Enum.reverse(acc), next, st}

      col(st, next) == c and line_start?(st, next) ->
        {key, after_colon} = block_key(st, next)
        map_entries(st, c, [{key, next, after_colon}], acc)

      true ->
        fail(st, next, "could not find expected ':'")
    end
  end

  defp block_key(st, pos) do
    {anchor, tag, after_props} = properties(st, pos)

    if anchor != nil or tag != nil,
      do: fail(st, pos, "properties on mapping keys are not supported")

    c = byte(st, after_props)

    {raw, stop} =
      cond do
        c in [?", ?'] ->
          {text, next} = quoted(st, pos, c)
          {{:scalar, :quoted, text}, skip_inline(st, next)}

        c == ?? and blank?(st, pos + 1) ->
          fail(st, pos, "complex mapping keys are not supported")

        c == ?- and blank?(st, pos + 1) ->
          fail(st, pos, "expected <block end>, but found '-'")

        c in [?[, ?{, ?*, ?|, ?>, ?@, ?`, ?%, ?:, ?,, ?], ?}] ->
          fail(st, pos, "could not find expected ':'")

        true ->
          {text, stop, _} = plain_line(st, pos, :block)
          {{:scalar, :plain, text}, stop}
      end

    if byte(st, stop) == ?: and blank?(st, stop + 1),
      do: {construct_key(st, pos, raw), stop + 1},
      else: fail(st, stop, "could not find expected ':'")
  end

  defp block_seq(st, pos, c) do
    {items, next, st} = seq_items(st, pos, c, [])
    {items, next, st}
  end

  defp seq_items(st, pos, c, acc) do
    {value, next, st} = block_value(st, pos + 1, c, :seq_item)
    next = skip_blank(st, next)
    acc = [value | acc]

    cond do
      byte(st, next) == nil or col(st, next) < c or doc_end?(st, next) ->
        {Enum.reverse(acc), next, st}

      col(st, next) == c and byte(st, next) == ?- and blank?(st, next + 1) and
          line_start?(st, next) ->
        seq_items(st, next, c, acc)

      col(st, next) == c ->
        {Enum.reverse(acc), next, st}

      true ->
        fail(st, next, "expected <block end>, but found another token")
    end
  end

  ## Properties

  defp properties(st, pos), do: properties(st, pos, nil, nil)

  defp properties(st, pos, anchor, tag) do
    case byte(st, pos) do
      ?& when anchor == nil ->
        {name, next} = anchor_name(st, pos + 1)
        props_next(st, next, name, tag)

      ?! when tag == nil ->
        {t, next} = tag_name(st, pos)
        props_next(st, next, anchor, t)

      _ ->
        {anchor, tag, pos}
    end
  end

  defp props_next(st, next, anchor, tag) do
    if blank?(st, next) or byte(st, next) in [?,, ?], ?}] do
      inline = skip_inline(st, next)

      if byte(st, inline) in [?&, ?!],
        do: properties(st, inline, anchor, tag),
        else: {anchor, tag, next}
    else
      fail(st, next, "expected alphabetic or numeric character")
    end
  end

  defp anchor_name(st, pos) do
    stop = scan_while(st, pos, &(&1 in ?0..?9 or &1 in ?a..?z or &1 in ?A..?Z or &1 in [?-, ?_]))

    if stop == pos,
      do: fail(st, pos, "expected alphabetic or numeric character"),
      else: {binary_part(st.s, pos, stop - pos), stop}
  end

  defp yaml_alias(st, pos) do
    {name, next} = anchor_name(st, pos + 1)

    case Map.fetch(st.anchors, name) do
      {:ok, value} -> {value, next}
      :error -> fail(st, pos, "found undefined alias '#{name}'")
    end
  end

  defp tag_name(st, pos) do
    stop = scan_while(st, pos, &(&1 not in [?\s, ?\t, ?\n, ?,, ?[, ?], ?{, ?}]))
    raw = binary_part(st.s, pos, stop - pos)

    tag =
      case raw do
        "!" -> :non_specific
        "!!" <> suffix -> "tag:yaml.org,2002:" <> suffix
        "!<" <> rest -> String.trim_trailing(rest, ">")
        other -> other
      end

    {tag, stop}
  end

  defp scan_while(st, pos, fun) do
    case byte(st, pos) do
      nil -> pos
      c -> if fun.(c), do: scan_while(st, pos + 1, fun), else: pos
    end
  end

  ## Plain scalars

  # The first line of a plain scalar: its text (trailing spaces trimmed),
  # where it stops and why (`:colon` before a `: `, else `:other`).
  defp plain_line(st, pos, context), do: plain_line(st, pos, pos, pos, context)

  defp plain_line(st, start, pos, last, context) do
    c = byte(st, pos)

    cond do
      c in [nil, ?\n] ->
        {binary_part(st.s, start, last - start), last, :other}

      c in [?\s, ?\t] ->
        if byte(st, pos + 1) == ?#,
          do: {binary_part(st.s, start, last - start), last, :other},
          else: plain_line(st, start, pos + 1, last, context)

      c == ?: and
          (blank?(st, pos + 1) or (context == :flow and byte(st, pos + 1) in [?,, ?[, ?], ?{, ?}])) ->
        {binary_part(st.s, start, last - start), last, :colon}

      context == :flow and c in [?,, ?[, ?], ?{, ?}] ->
        {binary_part(st.s, start, last - start), last, :other}

      true ->
        size = utf8_size(c)
        plain_line(st, start, pos + size, pos + size, context)
    end
  end

  defp utf8_size(c) when c < 0x80, do: 1
  defp utf8_size(c) when c >= 0xF0, do: 4
  defp utf8_size(c) when c >= 0xE0, do: 3
  defp utf8_size(_), do: 2

  # A plain scalar over as many lines as continue it: lines indented past
  # the enclosing block collection (any line in flow context), folded.
  defp plain_scalar(st, pos, indent, context) do
    {first, stop, _} = plain_line(st, pos, context)
    plain_more(st, [first], stop, indent, context)
  end

  defp plain_more(st, chunks, stop, indent, context) do
    after_ws = skip_inline(st, stop)

    if byte(st, after_ws) == ?\n do
      {breaks, next} = plain_blank_lines(st, after_ws + 1, 0, indent, context)
      c = col(st, next)

      continues =
        byte(st, next) not in [nil, ?#] and
          (context == :flow or c > indent) and
          not (c == 0 and marker?(st, next)) and
          not (context == :flow and byte(st, next) in [?,, ?[, ?], ?{, ?}]) and
          not (context == :block and byte(st, next) == ?: and blank?(st, next + 1))

      if continues do
        {text, line_stop, _} = plain_line(st, next, context)

        if text == "" do
          {IO.iodata_to_binary(Enum.reverse(chunks)), next}
        else
          sep = if breaks == 0, do: " ", else: String.duplicate("\n", breaks)
          plain_more(st, [text, sep | chunks], line_stop, indent, context)
        end
      else
        {IO.iodata_to_binary(Enum.reverse(chunks)), next}
      end
    else
      {IO.iodata_to_binary(Enum.reverse(chunks)), stop}
    end
  end

  # blank_lines/3 past a plain scalar, where (in block context) a tab left
  # of the scalar's indentation is an error, as libyaml has it.
  defp plain_blank_lines(st, pos, n, indent, context) do
    next = skip_inline(st, pos)

    if context == :block do
      tab = :binary.match(binary_part(st.s, pos, next - pos), "\t")

      if tab != :nomatch and elem(tab, 0) < indent + 1,
        do: fail(st, pos + elem(tab, 0), "found a tab character that violates indentation")
    end

    if byte(st, next) == ?\n,
      do: plain_blank_lines(st, next + 1, n + 1, indent, context),
      else: {n, next}
  end

  # Lines holding only spaces and tabs after a line break: how many, and
  # where the next line's content starts.
  defp blank_lines(st, pos, n) do
    next = skip_inline(st, pos)

    if byte(st, next) == ?\n,
      do: blank_lines(st, next + 1, n + 1),
      else: {n, next}
  end

  ## Quoted scalars

  defp quoted(st, pos, quote), do: quoted(st, pos + 1, quote, [])

  defp quoted(st, pos, quote, acc) do
    case byte(st, pos) do
      nil ->
        fail(st, pos, "found unexpected end of stream while scanning a quoted scalar")

      ?' when quote == ?' ->
        if byte(st, pos + 1) == ?',
          do: quoted(st, pos + 2, quote, ["'" | acc]),
          else: {IO.iodata_to_binary(Enum.reverse(acc)), pos + 1}

      ?" when quote == ?" ->
        {IO.iodata_to_binary(Enum.reverse(acc)), pos + 1}

      ?\\ when quote == ?" ->
        escape(st, pos, acc)

      c when c in [?\s, ?\t] ->
        stop = skip_inline(st, pos)

        if byte(st, stop) == ?\n,
          do: quoted_break(st, stop, quote, acc),
          else: quoted(st, stop, quote, [binary_part(st.s, pos, stop - pos) | acc])

      ?\n ->
        quoted_break(st, pos, quote, acc)

      c ->
        size = utf8_size(c)
        quoted(st, pos + size, quote, [binary_part(st.s, pos, size) | acc])
    end
  end

  defp quoted_break(st, pos, quote, acc) do
    {breaks, next} = blank_lines(st, pos + 1, 0)

    if col(st, next) == 0 and marker?(st, next),
      do: fail(st, next, "found unexpected document separator")

    sep = if breaks == 0, do: " ", else: String.duplicate("\n", breaks)
    quoted(st, next, quote, [sep | acc])
  end

  @escapes %{
    ?0 => "\0",
    ?a => "\a",
    ?b => "\b",
    ?t => "\t",
    ?\t => "\t",
    ?n => "\n",
    ?v => "\v",
    ?f => "\f",
    ?r => "\r",
    ?e => "\e",
    ?\s => " ",
    ?" => "\"",
    ?/ => "/",
    ?\\ => "\\",
    ?N => "\u0085",
    ?_ => "\u00a0",
    ?L => "\u2028",
    ?P => "\u2029"
  }

  defp escape(st, pos, acc) do
    c = byte(st, pos + 1)

    cond do
      Map.has_key?(@escapes, c) ->
        quoted(st, pos + 2, ?", [@escapes[c] | acc])

      c in [?x, ?u, ?U] ->
        n = %{?x => 2, ?u => 4, ?U => 8}[c]
        hex = if pos + 2 + n <= byte_size(st.s), do: binary_part(st.s, pos + 2, n), else: ""

        case Integer.parse(hex, 16) do
          {code, ""} when byte_size(hex) == n ->
            if code in 0xD800..0xDFFF or code > 0x10FFFF,
              do: fail(st, pos, "found an invalid Unicode character escape")

            quoted(st, pos + 2 + n, ?", [<<code::utf8>> | acc])

          _ ->
            fail(st, pos, "expected escape sequence of #{n} hexadecimal numbers")
        end

      c == ?\n ->
        {breaks, next} = blank_lines(st, pos + 2, 0)
        quoted(st, next, ?", [String.duplicate("\n", breaks) | acc])

      true ->
        fail(st, pos, "found unknown escape character")
    end
  end

  ## Block scalars

  defp block_scalar(st, pos, indent) do
    folded = byte(st, pos) == ?>
    {chomping, increment, header_end} = block_header(st, pos + 1, nil, nil)
    p = skip_inline(st, header_end)

    p =
      case byte(st, p) do
        ?# ->
          line_end(st, p)

        _ ->
          p
      end

    p =
      case byte(st, p) do
        nil -> p
        ?\n -> p + 1
        _ -> fail(st, p, "expected a comment or a line break")
      end

    min_indent = max(indent + 1, 1)

    {breaks, p, block_indent} =
      if increment == nil do
        {breaks, p, max_indent} = block_indentation(st, p, [], 0)
        {breaks, p, max(min_indent, max_indent)}
      else
        block_indent = min_indent + increment - 1
        {breaks, p} = block_breaks(st, p, block_indent)
        {breaks, p, block_indent}
      end

    {chunks, line_break, breaks, p} = block_lines(st, p, block_indent, folded, breaks, [], "")

    chunks =
      case chomping do
        :strip -> chunks
        :clip -> [line_break | chunks]
        :keep -> Enum.reverse(breaks) ++ [line_break | chunks]
      end

    {chunks |> Enum.reverse() |> IO.iodata_to_binary(), p}
  end

  defp block_header(st, pos, chomping, increment) do
    case byte(st, pos) do
      c when c in [?+, ?-] and chomping == nil ->
        block_header(st, pos + 1, if(c == ?+, do: :keep, else: :strip), increment)

      c when c in ?1..?9 and increment == nil ->
        block_header(st, pos + 1, chomping, c - ?0)

      ?0 when increment == nil ->
        fail(st, pos, "expected indentation indicator in the range 1-9, but found 0")

      _ ->
        {chomping || :clip, increment, pos}
    end
  end

  defp block_indentation(st, pos, breaks, max_indent) do
    case byte(st, pos) do
      ?\t ->
        fail(st, pos, "found a tab character where an indentation space is expected")

      ?\s ->
        c = col(st, pos) + 1
        block_indentation(st, pos + 1, breaks, max(max_indent, c))

      ?\n ->
        block_indentation(st, pos + 1, ["\n" | breaks], max_indent)

      _ ->
        {breaks, pos, max_indent}
    end
  end

  defp block_breaks(st, pos, indent), do: block_breaks(st, pos, indent, [])

  defp block_breaks(st, pos, indent, breaks) do
    pos = indent_spaces(st, pos, indent)

    case byte(st, pos) do
      ?\n ->
        block_breaks(st, pos + 1, indent, ["\n" | breaks])

      ?\t ->
        if col(st, pos) < indent,
          do: fail(st, pos, "found a tab character where an indentation space is expected"),
          else: {breaks, pos}

      _ ->
        {breaks, pos}
    end
  end

  defp indent_spaces(st, pos, indent) do
    if col(st, pos) < indent and byte(st, pos) == ?\s,
      do: indent_spaces(st, pos + 1, indent),
      else: pos
  end

  defp block_lines(st, pos, indent, folded, breaks, chunks, line_break) do
    if col(st, pos) == indent and byte(st, pos) != nil do
      chunks = Enum.reverse(breaks) |> Enum.reduce(chunks, &[&1 | &2])
      leading_non_space = byte(st, pos) not in [?\s, ?\t]
      stop = line_end(st, pos)
      chunks = [binary_part(st.s, pos, stop - pos) | chunks]
      {line_break, p} = if byte(st, stop) == ?\n, do: {"\n", stop + 1}, else: {"", stop}
      {breaks, p} = block_breaks(st, p, indent)

      if col(st, p) == indent and byte(st, p) != nil do
        chunks =
          if folded and line_break == "\n" and leading_non_space and byte(st, p) not in [?\s, ?\t] do
            if breaks == [], do: [" " | chunks], else: chunks
          else
            [line_break | chunks]
          end

        block_lines(st, p, indent, folded, breaks, chunks, line_break)
      else
        {chunks, line_break, breaks, p}
      end
    else
      {chunks, line_break, breaks, pos}
    end
  end

  ## Flow collections

  defp flow_node(st, pos) do
    {anchor, tag, after_props} = properties(st, pos)
    p = if after_props == pos, do: pos, else: skip_flow_blank(st, after_props)

    {raw, next, st} =
      case byte(st, p) do
        ?[ ->
          {items, next, st} = flow_seq(st, skip_flow_blank(st, p + 1), [])
          {{:seq, items}, next, st}

        ?{ ->
          {pairs, next, st} = flow_map(st, skip_flow_blank(st, p + 1), [])
          {{:map, pairs}, next, st}

        c when c in [?", ?'] ->
          {text, next} = quoted(st, p, c)
          {{:scalar, :quoted, text}, next, st}

        ?* ->
          {value, next} = yaml_alias(st, p)
          {{:value, value}, next, st}

        c when c in [?,, ?], ?}] and after_props != pos ->
          {{:scalar, :plain, ""}, p, st}

        c when c in [nil, ?,, ?], ?}] ->
          fail(st, p, "while parsing a flow node, did not find expected node content")

        c when c in [?@, ?`, ?%, ?|, ?>, ?#] ->
          fail(st, p, "found character that cannot start any token")

        _ ->
          if byte(st, p) in [?-, ??, ?:] and blank?(st, p + 1),
            do: fail(st, p, "this flow indicator is not supported")

          {text, next} = plain_scalar(st, p, -1, :flow)
          {{:scalar, :plain, text}, next, st}
      end

    value = if tag, do: apply_tag(st, pos, tag, raw), else: construct(st, pos, raw)
    {value, next, put_anchor(st, anchor, value)}
  end

  defp skip_flow_blank(st, pos) do
    case byte(st, pos) do
      c when c in [?\s, ?\t, ?\n] -> skip_flow_blank(st, pos + 1)
      ?# -> skip_flow_blank(st, line_end(st, pos))
      _ -> pos
    end
  end

  defp flow_seq(st, pos, acc) do
    case byte(st, pos) do
      nil ->
        fail(st, pos, "while parsing a flow sequence, did not find expected ',' or ']'")

      ?] ->
        {Enum.reverse(acc), pos + 1, st}

      ?? ->
        fail(st, pos, "complex mapping keys are not supported")

      _ ->
        {item, next, st} = flow_node(st, pos)
        next = skip_flow_blank(st, next)

        {item, next, st} =
          if byte(st, next) == ?: do
            vpos = skip_flow_blank(st, next + 1)

            {value, vnext, st} =
              if byte(st, vpos) in [?,, ?]], do: {nil, vpos, st}, else: flow_node(st, vpos)

            {build_map(st, pos, [{item, value, pos}]), skip_flow_blank(st, vnext), st}
          else
            {item, next, st}
          end

        flow_seq_next(st, next, [item | acc], ?])
    end
  end

  defp flow_seq_next(st, pos, acc, close) do
    case byte(st, pos) do
      ?, -> flow_seq(st, skip_flow_blank(st, pos + 1), acc)
      ^close -> {Enum.reverse(acc), pos + 1, st}
      _ -> fail(st, pos, "while parsing a flow sequence, did not find expected ',' or ']'")
    end
  end

  defp flow_map(st, pos, acc) do
    case byte(st, pos) do
      nil ->
        fail(st, pos, "while parsing a flow mapping, did not find expected ',' or '}'")

      ?} ->
        {Enum.reverse(acc), pos + 1, st}

      c when c in [??, ?:] ->
        fail(st, pos, "complex or empty mapping keys are not supported")

      _ ->
        {key, next, st} = flow_node(st, pos)
        next = skip_flow_blank(st, next)

        {value, next, st} =
          if byte(st, next) == ?: do
            vpos = skip_flow_blank(st, next + 1)
            if byte(st, vpos) in [?,, ?}], do: {nil, vpos, st}, else: flow_node(st, vpos)
          else
            {nil, next, st}
          end

        next = skip_flow_blank(st, next)
        acc = [{key, value, pos} | acc]

        case byte(st, next) do
          ?, -> flow_map(st, skip_flow_blank(st, next + 1), acc)
          ?} -> {Enum.reverse(acc), next + 1, st}
          _ -> fail(st, next, "while parsing a flow mapping, did not find expected ',' or '}'")
        end
    end
  end

  ## Construction

  defp construct(st, pos, raw) do
    case construct_any(st, pos, raw) do
      :merge ->
        fail(st, pos, "could not determine a constructor for the tag 'tag:yaml.org,2002:merge'")

      value ->
        value
    end
  end

  defp construct_any(_st, _pos, {:value, value}), do: value
  defp construct_any(st, pos, {:scalar, :plain, text}), do: resolve_plain(st, pos, text)
  defp construct_any(st, pos, raw), do: construct_rest(st, pos, raw)
  defp construct_rest(_st, _pos, {:scalar, _, text}), do: text
  defp construct_rest(_st, _pos, {:seq, items}), do: items
  defp construct_rest(st, pos, {:map, pairs}), do: build_map(st, pos, pairs)

  defp construct_key(st, pos, raw) do
    case construct_any(st, pos, raw) do
      value when is_list(value) -> fail(st, pos, "found unhashable key")
      %Object{} -> fail(st, pos, "found unhashable key")
      value -> value
    end
  end

  @yaml "tag:yaml.org,2002:"

  defp apply_tag(st, pos, :non_specific, raw), do: construct(st, pos, raw)
  defp apply_tag(_st, _pos, @yaml <> "str", {:scalar, _, text}), do: text
  defp apply_tag(_st, _pos, @yaml <> "null", {:scalar, _, _}), do: nil

  defp apply_tag(st, pos, @yaml <> "bool", {:scalar, _, text}) do
    case String.downcase(text) do
      t when t in ["yes", "true", "on"] -> true
      f when f in ["no", "false", "off"] -> false
      _ -> fail(st, pos, "could not construct a bool from #{inspect(text)}")
    end
  end

  defp apply_tag(st, pos, @yaml <> "int", {:scalar, _, text}) do
    case int_value(text) do
      {:ok, value} -> value
      :error -> fail(st, pos, "invalid literal for int(): #{inspect(text)}")
    end
  end

  defp apply_tag(st, pos, @yaml <> "float", {:scalar, _, text}) do
    case explicit_float(text) do
      {:ok, value} -> value
      :error -> fail(st, pos, "could not convert string to float: #{inspect(text)}")
    end
  end

  defp apply_tag(st, pos, @yaml <> "timestamp", {:scalar, _, text}) do
    case timestamp(text) do
      {:ok, value} -> value
      _ -> fail(st, pos, "could not construct a timestamp from #{inspect(text)}")
    end
  end

  defp apply_tag(_st, _pos, @yaml <> "seq", {:seq, items}), do: items
  defp apply_tag(_st, _pos, @yaml <> "seq", {:value, items}) when is_list(items), do: items
  defp apply_tag(st, pos, @yaml <> "map", {:map, pairs}), do: build_map(st, pos, pairs)
  defp apply_tag(_st, _pos, @yaml <> "map", {:value, %Object{} = map}), do: map

  defp apply_tag(st, pos, tag, _raw),
    do: fail(st, pos, "could not determine a constructor for the tag '#{tag}'")

  # A mapping as a Python dict: merge keys (`<<`) first, then the rest; a
  # repeated key keeps its first place and its last value.
  defp build_map(st, pos, pairs) do
    {merges, own} = Enum.split_with(pairs, fn {k, _, _} -> k == :merge end)

    merged =
      Enum.flat_map(merges, fn {_, value, kpos} ->
        case value do
          %Object{pairs: p} ->
            p

          list when is_list(list) ->
            Enum.each(list, fn
              %Object{} -> :ok
              _ -> fail(st, kpos, "expected a mapping for merging")
            end)

            list |> Enum.reverse() |> Enum.flat_map(& &1.pairs)

          _ ->
            fail(st, kpos, "expected a mapping or list of mappings for merging")
        end
      end)

    all =
      merged ++
        Enum.map(own, fn {k, v, kpos} ->
          if is_list(k) or is_struct(k, Object), do: fail(st, kpos, "found unhashable key")
          {k, v}
        end)

    pairs =
      Enum.reduce(all, [], fn {k, v}, acc ->
        id = key_id(k)

        case Enum.find_index(acc, fn {k2, _} -> key_id(k2) == id end) do
          nil -> [{k, v} | acc]
          i -> List.update_at(acc, i, fn {k2, _} -> {k2, v} end)
        end
      end)

    _ = pos
    %Object{pairs: Enum.reverse(pairs)}
  end

  defp key_id(true), do: {:num, 1}
  defp key_id(false), do: {:num, 0}
  defp key_id(n) when is_integer(n), do: {:num, n}

  defp key_id(f) when is_float(f) do
    if f == Float.round(f) and abs(f) < 1.0e18, do: {:num, trunc(f)}, else: {:float, f}
  end

  defp key_id(other), do: other

  ## Implicit resolution (PyYAML's Resolver, YAML 1.1)

  @bool ~r/\A(?:yes|Yes|YES|no|No|NO|true|True|TRUE|false|False|FALSE|on|On|ON|off|Off|OFF)\z/
  @float ~r/\A(?:[-+]?(?:[0-9][0-9_]*)\.[0-9_]*(?:[eE][-+][0-9]+)?|\.[0-9][0-9_]*(?:[eE][-+][0-9]+)?|[-+]?[0-9][0-9_]*(?::[0-5]?[0-9])+\.[0-9_]*|[-+]?\.(?:inf|Inf|INF)|\.(?:nan|NaN|NAN))\z/
  @int ~r/\A(?:[-+]?0b[0-1_]+|[-+]?0[0-7_]+|[-+]?(?:0|[1-9][0-9_]*)|[-+]?0x[0-9a-fA-F_]+|[-+]?[1-9][0-9_]*(?::[0-5]?[0-9])+)\z/
  @null ~r/\A(?:~|null|Null|NULL|)\z/
  @timestamp ~r/\A(?:([0-9]{4})-([0-9]{2})-([0-9]{2})|([0-9]{4})-([0-9]{1,2})-([0-9]{1,2})(?:[Tt]|[ \t]+)([0-9]{1,2}):([0-9]{2}):([0-9]{2})(?:\.([0-9]*))?(?:[ \t]*(Z|([-+])([0-9]{1,2})(?::([0-9]{2}))?))?)\z/

  defp resolve_plain(st, pos, text) do
    cond do
      Regex.match?(@bool, text) ->
        String.downcase(text) in ["yes", "true", "on"]

      Regex.match?(@int, text) ->
        {:ok, value} = int_value(text)
        value

      Regex.match?(@float, text) ->
        implicit_float(text)

      Regex.match?(@null, text) ->
        nil

      text == "<<" ->
        :merge

      text == "=" ->
        fail(st, pos, "could not determine a constructor for the tag 'tag:yaml.org,2002:value'")

      Regex.match?(@timestamp, text) ->
        case timestamp(text) do
          {:ok, value} -> value
          :error -> fail(st, pos, "could not construct a timestamp from #{inspect(text)}")
        end

      true ->
        text
    end
  end

  # SafeConstructor.construct_yaml_int.
  defp int_value(text) do
    value = String.replace(text, "_", "")

    {sign, value} =
      case value do
        "-" <> rest -> {-1, rest}
        "+" <> rest -> {1, rest}
        _ -> {1, value}
      end

    parsed =
      cond do
        value == "0" -> {0, ""}
        String.starts_with?(value, "0b") -> Integer.parse(String.slice(value, 2..-1//1), 2)
        String.starts_with?(value, "0x") -> Integer.parse(String.slice(value, 2..-1//1), 16)
        String.starts_with?(value, "0") and value != "" -> Integer.parse(value, 8)
        String.contains?(value, ":") -> sexagesimal(value, &Integer.parse/1)
        true -> Integer.parse(String.trim(value))
      end

    case parsed do
      {n, ""} -> {:ok, sign * n}
      _ -> :error
    end
  end

  defp sexagesimal(value, parse) do
    value
    |> String.split(":")
    |> Enum.reduce_while({0, ""}, fn part, {acc, _} ->
      case parse.(part) do
        {n, ""} -> {:cont, {acc * 60 + n, ""}}
        _ -> {:halt, :error}
      end
    end)
  end

  # SafeConstructor.construct_yaml_float on text the float pattern matched.
  defp implicit_float(text) do
    value = text |> String.replace("_", "") |> String.downcase()

    {sign, value} =
      case value do
        "-" <> rest -> {-1, rest}
        "+" <> rest -> {1, rest}
        _ -> {1, value}
      end

    cond do
      value == ".inf" ->
        if sign < 0, do: :neg_inf, else: :inf

      value == ".nan" ->
        :nan

      String.contains?(value, ":") ->
        [last | rest] = value |> String.split(":") |> Enum.reverse()
        {f, ""} = Float.parse(float_text(last))

        whole =
          rest
          |> Enum.reverse()
          |> Enum.reduce(0, fn part, acc -> acc * 60 + String.to_integer(part) end)

        sign * (whole * 60 + f)

      true ->
        {:ok, f} = py_float(value)
        signed(sign, f)
    end
  end

  defp signed(1, f), do: f
  defp signed(-1, :inf), do: :neg_inf
  defp signed(-1, :neg_inf), do: :inf
  defp signed(-1, :nan), do: :nan
  defp signed(-1, f), do: -f

  defp float_text("." <> _ = text), do: "0" <> text
  defp float_text(text), do: if(String.ends_with?(text, "."), do: text <> "0", else: text)

  # `!!float`: construct_yaml_float on any text, through Python's float().
  defp explicit_float(text) do
    value = text |> String.replace("_", "") |> String.downcase()

    {sign, rest} =
      case value do
        "-" <> rest -> {-1, rest}
        "+" <> rest -> {1, rest}
        _ -> {1, value}
      end

    cond do
      rest == ".inf" -> {:ok, signed(sign, :inf)}
      rest == ".nan" -> {:ok, :nan}
      String.contains?(rest, ":") -> {:ok, implicit_float(text)}
      true -> with {:ok, f} <- py_float(String.trim(rest)), do: {:ok, signed(sign, f)}
    end
  end

  defp py_float(text) do
    cond do
      text in ["inf", "infinity"] ->
        {:ok, :inf}

      text == "nan" ->
        {:ok, :nan}

      true ->
        case Regex.run(~r/\A([-+]?)([0-9]*)(?:\.([0-9]*))?(?:e([-+]?[0-9]+))?\z/, text) do
          [_, sign, int | rest] when int != "" or (rest != [] and hd(rest) != "") ->
            [frac, exp] = rest ++ List.duplicate("", 2 - length(rest))
            int = if int == "", do: "0", else: int
            frac = if frac in ["", nil], do: "", else: "." <> frac
            exp = if exp == "", do: "", else: "e" <> exp
            {:ok, PyJSON.float_from_parts(sign <> int, frac, exp)}

          _ ->
            :error
        end
    end
  end

  # SafeConstructor.construct_yaml_timestamp.
  defp timestamp(text) do
    case Regex.run(@timestamp, text) do
      [_, y, m, d] ->
        date(String.to_integer(y), String.to_integer(m), String.to_integer(d))

      [_, "", "", "", y, m, d, h, mi, s | rest] ->
        [fraction, tz, tz_sign, tz_h, tz_m] = rest ++ List.duplicate("", 5 - length(rest))

        us =
          case fraction do
            "" -> 0
            f -> f |> String.slice(0, 6) |> String.pad_trailing(6, "0") |> String.to_integer()
          end

        offset =
          cond do
            tz_sign != "" ->
              secs =
                String.to_integer(tz_h) * 3600 +
                  if(tz_m == "", do: 0, else: String.to_integer(tz_m) * 60)

              if tz_sign == "-", do: -secs, else: secs

            tz != "" ->
              0

            true ->
              nil
          end

        [y, m, d, h, mi, s] = Enum.map([y, m, d, h, mi, s], &String.to_integer/1)

        with {:ok, _} <- date(y, m, d),
             true <- h < 24 and mi < 60 and s < 60 and (offset == nil or abs(offset) < 86_400) do
          {:ok, {:datetime, y, m, d, h, mi, s, us, offset}}
        else
          _ -> :error
        end
    end
  end

  defp date(y, m, d) do
    if y >= 1 and m in 1..12 and d >= 1 and d <= :calendar.last_day_of_the_month(y, m),
      do: {:ok, {:date, y, m, d}},
      else: :error
  end

  ## Python's str() and repr()

  @doc "Python's `str()` of a loaded value."
  def py_str(s) when is_binary(s), do: s
  def py_str({:date, y, m, d}), do: "#{pad(y, 4)}-#{pad(m, 2)}-#{pad(d, 2)}"

  def py_str({:datetime, y, m, d, h, mi, s, us, tz}) do
    base = "#{pad(y, 4)}-#{pad(m, 2)}-#{pad(d, 2)} #{pad(h, 2)}:#{pad(mi, 2)}:#{pad(s, 2)}"
    base = if us > 0, do: base <> "." <> pad(us, 6), else: base
    if tz == nil, do: base, else: base <> tz_str(tz)
  end

  def py_str(other) when is_list(other) or is_struct(other, Object), do: py_repr(other)
  def py_str(other), do: Validators.py_str(other)

  @doc "Python's `repr()` of a loaded value."
  def py_repr(s) when is_binary(s), do: Validators.py_repr(s)
  def py_repr(list) when is_list(list), do: "[" <> Enum.map_join(list, ", ", &py_repr/1) <> "]"

  def py_repr(%Object{pairs: pairs}),
    do:
      "{" <> Enum.map_join(pairs, ", ", fn {k, v} -> py_repr(k) <> ": " <> py_repr(v) end) <> "}"

  def py_repr({:date, y, m, d}), do: "datetime.date(#{y}, #{m}, #{d})"

  def py_repr({:datetime, y, m, d, h, mi, s, us, tz}) do
    fields =
      cond do
        us != 0 -> [y, m, d, h, mi, s, us]
        s != 0 -> [y, m, d, h, mi, s]
        true -> [y, m, d, h, mi]
      end

    tz_part = if tz == nil, do: "", else: ", tzinfo=" <> tz_repr(tz)
    "datetime.datetime(" <> Enum.join(fields, ", ") <> tz_part <> ")"
  end

  def py_repr(other), do: Validators.py_str(other)

  defp tz_str(offset) do
    sign = if offset < 0, do: "-", else: "+"
    a = abs(offset)
    "#{sign}#{pad(div(a, 3600), 2)}:#{pad(div(rem(a, 3600), 60), 2)}"
  end

  defp tz_repr(0), do: "datetime.timezone.utc"

  defp tz_repr(offset) do
    days = Integer.floor_div(offset, 86_400)
    secs = offset - days * 86_400

    parts =
      if(days != 0, do: ["days=#{days}"], else: []) ++
        if(secs != 0, do: ["seconds=#{secs}"], else: [])

    "datetime.timezone(datetime.timedelta(#{Enum.join(parts, ", ")}))"
  end

  defp pad(n, w), do: n |> Integer.to_string() |> String.pad_leading(w, "0")
end
