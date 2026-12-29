defmodule ActorBox.PyJSON do
  @moduledoc """
  JSON as the Python server reads and writes it.

  `decode/1` follows `json.loads` on request bytes (what Starlette's
  `request.json()` does): the same accepted documents (`NaN`, `Infinity`,
  duplicate keys where the last value wins at the first key's place), and on
  failure the same message and character position, which FastAPI echoes in
  its `json_invalid` 422. Objects decode to `ActorBox.PyJSON.Object`, which
  keeps key order; the special floats decode to `:nan`, `:inf` and `:neg_inf`.

  `encode!/1` follows `json.dumps(..., ensure_ascii=False,
  separators=(",", ":"), allow_nan=False)`, the encoding of Starlette's
  `JSONResponse`, floats spelled as Python's `repr` spells them.

  Known gap: a lone surrogate escape (`"\\ud83d"`) decodes to U+FFFD, since
  an Elixir string cannot hold one.
  """

  defmodule Object do
    @moduledoc """
    A JSON object with its keys in document order. The helpers behave as a
    Python dict does: `put/3` replaces a value in place or appends a new key.
    """
    defstruct pairs: []
    @type t :: %__MODULE__{pairs: [{String.t(), term}]}

    @doc "The value under `key`, or `default`."
    def get(%__MODULE__{pairs: pairs}, key, default \\ nil) do
      case List.keyfind(pairs, key, 0) do
        {_, value} -> value
        nil -> default
      end
    end

    @doc "`{:ok, value}` or `:error`."
    def fetch(%__MODULE__{pairs: pairs}, key) do
      case List.keyfind(pairs, key, 0) do
        {_, value} -> {:ok, value}
        nil -> :error
      end
    end

    def has_key?(%__MODULE__{pairs: pairs}, key), do: List.keymember?(pairs, key, 0)

    @doc "`d[key] = value`: in place when present, appended otherwise."
    def put(%__MODULE__{pairs: pairs} = object, key, value) do
      if List.keymember?(pairs, key, 0),
        do: %{object | pairs: List.keyreplace(pairs, key, 0, {key, value})},
        else: %{object | pairs: pairs ++ [{key, value}]}
    end

    @doc "`d.setdefault(key, value)`."
    def put_new(object, key, value),
      do: if(has_key?(object, key), do: object, else: put(object, key, value))

    @doc "`d.pop(key, None)`: `{value, object}`."
    def pop(%__MODULE__{pairs: pairs} = object, key, default \\ nil) do
      case List.keytake(pairs, key, 0) do
        {{_, value}, rest} -> {value, %{object | pairs: rest}}
        nil -> {default, object}
      end
    end

    def delete(object, key), do: object |> pop(key) |> elem(1)
    def keys(%__MODULE__{pairs: pairs}), do: Enum.map(pairs, &elem(&1, 0))
  end

  defmodule DecodeError do
    defexception [:msg, :pos]
    @impl true
    def message(%{msg: msg, pos: pos}), do: "#{msg} (char #{pos})"
  end

  @ws [?\s, ?\t, ?\n, ?\r]
  @escapes %{
    ?" => ?",
    ?\\ => ?\\,
    ?/ => ?/,
    ?b => ?\b,
    ?f => ?\f,
    ?n => ?\n,
    ?r => ?\r,
    ?t => ?\t
  }

  @doc """
  Decode request bytes. Returns `{:ok, value}`, `{:error, %DecodeError{}}`
  with the position in characters, or `{:error, :encoding}` when the bytes
  are not UTF-8 (Python raises a `UnicodeDecodeError`, and FastAPI answers
  400).
  """
  @spec decode(binary) :: {:ok, term} | {:error, DecodeError.t() | :encoding}
  def decode(<<0xEF, 0xBB, 0xBF, rest::binary>>), do: decode(rest)

  def decode(bytes) when is_binary(bytes) do
    if String.valid?(bytes) do
      try do
        {value, pos} = scan!(bytes, skip_ws(bytes, 0))
        pos = skip_ws(bytes, pos)
        if pos != byte_size(bytes), do: fail!("Extra data", pos)
        {:ok, value}
      catch
        {:json_error, msg, byte_pos} ->
          chars = bytes |> binary_part(0, byte_pos) |> String.to_charlist() |> length()
          {:error, %DecodeError{msg: msg, pos: chars}}
      end
    else
      {:error, :encoding}
    end
  end

  defp fail!(msg, pos), do: throw({:json_error, msg, pos})

  defp at(s, pos) when pos < byte_size(s), do: :binary.at(s, pos)
  defp at(_s, _pos), do: nil

  defp skip_ws(s, pos) do
    if at(s, pos) in @ws, do: skip_ws(s, pos + 1), else: pos
  end

  defp starts?(s, pos, word),
    do: byte_size(s) - pos >= byte_size(word) and binary_part(s, pos, byte_size(word)) == word

  # One value at `pos`; "Expecting value" names `pos` when there is none.
  defp scan!(s, pos) do
    case at(s, pos) do
      ?" -> scan_string!(s, pos + 1)
      ?{ -> scan_object!(s, pos + 1)
      ?[ -> scan_array!(s, pos + 1)
      ?n -> literal!(s, pos, "null", nil)
      ?t -> literal!(s, pos, "true", true)
      ?f -> literal!(s, pos, "false", false)
      _ -> scan_number!(s, pos)
    end
  end

  defp literal!(s, pos, word, value) do
    if starts?(s, pos, word),
      do: {value, pos + byte_size(word)},
      else: fail!("Expecting value", pos)
  end

  @number ~r/\A(-?(?:0|[1-9][0-9]*))(\.[0-9]+)?([eE][-+]?[0-9]+)?/

  defp scan_number!(s, pos) do
    rest = binary_part(s, pos, byte_size(s) - pos)

    case Regex.run(@number, rest) do
      [whole, int] ->
        {String.to_integer(int), pos + byte_size(whole)}

      [whole, int, frac | exp] ->
        {float_from_parts(int, frac, List.first(exp, "")), pos + byte_size(whole)}

      nil ->
        cond do
          starts?(s, pos, "NaN") -> {:nan, pos + 3}
          starts?(s, pos, "Infinity") -> {:inf, pos + 8}
          starts?(s, pos, "-Infinity") -> {:neg_inf, pos + 9}
          true -> fail!("Expecting value", pos)
        end
    end
  end

  @doc """
  Python's `float()` of a literal split into its signed integer part, its
  fraction (`".5"` or `""`) and its exponent (`"e-3"` or `""`): out of
  range is an infinity, below range is zero.
  """
  def float_from_parts(int, frac, exp) do
    frac = if frac == "", do: ".0", else: frac
    exp = if exp == "", do: "e0", else: exp

    try do
      :erlang.binary_to_float(int <> frac <> exp)
    rescue
      ArgumentError ->
        negative? = String.starts_with?(int, "-")

        case {String.starts_with?(exp, ["e-", "E-"]), negative?} do
          {false, false} -> :inf
          {false, true} -> :neg_inf
          {true, false} -> 0.0
          {true, true} -> -0.0
        end
    end
  end

  @string_stops [<<?">>, <<?\\>> | for(c <- 0..31, do: <<c>>)]

  # `pos` is just after the opening quote.
  defp scan_string!(s, pos), do: scan_string!(s, pos, pos - 1, [])

  defp scan_string!(s, pos, begin, acc) do
    case :binary.match(s, @string_stops, scope: {pos, byte_size(s) - pos}) do
      :nomatch ->
        fail!("Unterminated string starting at", begin)

      {stop, 1} ->
        acc = [acc | binary_part(s, pos, stop - pos)]

        case :binary.at(s, stop) do
          ?" -> {IO.iodata_to_binary(acc), stop + 1}
          ?\\ -> escape!(s, stop, begin, acc)
          _control -> fail!("Invalid control character at", stop)
        end
    end
  end

  defp escape!(s, backslash, begin, acc) do
    case at(s, backslash + 1) do
      nil ->
        fail!("Unterminated string starting at", begin)

      ?u ->
        {code, next} = unicode_escape!(s, backslash + 1)
        scan_string!(s, next, begin, [acc | <<code::utf8>>])

      c ->
        case Map.fetch(@escapes, c) do
          {:ok, char} -> scan_string!(s, backslash + 2, begin, [acc, char])
          :error -> fail!("Invalid \\escape", backslash)
        end
    end
  end

  # `u_pos` is the "u" of "\uXXXX". A high surrogate followed by an escaped
  # low one makes one character; a lone surrogate becomes U+FFFD.
  defp unicode_escape!(s, u_pos) do
    high = hex4!(s, u_pos)
    next = u_pos + 5

    cond do
      high in 0xD800..0xDBFF and starts?(s, next, "\\u") ->
        low = hex4!(s, next + 1)

        if low in 0xDC00..0xDFFF,
          do: {0x10000 + Bitwise.bor(Bitwise.bsl(high - 0xD800, 10), low - 0xDC00), next + 6},
          else: {0xFFFD, next}

      high in 0xD800..0xDFFF ->
        {0xFFFD, next}

      true ->
        {high, next}
    end
  end

  defp hex4!(s, u_pos) do
    with true <- byte_size(s) >= u_pos + 5,
         hex = binary_part(s, u_pos + 1, 4),
         true <- hex =~ ~r/\A[0-9A-Fa-f]{4}\z/ do
      String.to_integer(hex, 16)
    else
      _ -> fail!("Invalid \\uXXXX escape", u_pos)
    end
  end

  # `pos` is just after "{". Duplicate keys keep the first key's place and
  # the last value, as a Python dict does.
  defp scan_object!(s, pos) do
    pos = skip_ws(s, pos)

    case at(s, pos) do
      ?} -> {%Object{}, pos + 1}
      ?" -> object_members!(s, pos + 1, [])
      _ -> fail!("Expecting property name enclosed in double quotes", pos)
    end
  end

  defp object_members!(s, pos, pairs) do
    {key, pos} = scan_string!(s, pos)
    pos = skip_ws(s, pos)
    if at(s, pos) != ?:, do: fail!("Expecting ':' delimiter", pos)
    {value, pos} = scan!(s, skip_ws(s, pos + 1))
    pairs = put_pair(pairs, key, value)
    pos = skip_ws(s, pos)

    case at(s, pos) do
      ?} ->
        {%Object{pairs: Enum.reverse(pairs)}, pos + 1}

      ?, ->
        next = skip_ws(s, pos + 1)

        case at(s, next) do
          ?" -> object_members!(s, next + 1, pairs)
          ?} -> fail!("Illegal trailing comma before end of object", pos)
          _ -> fail!("Expecting property name enclosed in double quotes", next)
        end

      _ ->
        fail!("Expecting ',' delimiter", pos)
    end
  end

  defp put_pair(pairs, key, value) do
    if List.keymember?(pairs, key, 0),
      do: List.keyreplace(pairs, key, 0, {key, value}),
      else: [{key, value} | pairs]
  end

  # `pos` is just after "[".
  defp scan_array!(s, pos) do
    pos = skip_ws(s, pos)
    if at(s, pos) == ?], do: {[], pos + 1}, else: array_items!(s, pos, [])
  end

  defp array_items!(s, pos, items) do
    {value, pos} = scan!(s, pos)
    items = [value | items]
    pos = skip_ws(s, pos)

    case at(s, pos) do
      ?] ->
        {Enum.reverse(items), pos + 1}

      ?, ->
        next = skip_ws(s, pos + 1)
        if at(s, next) == ?], do: fail!("Illegal trailing comma before end of array", pos)
        array_items!(s, next, items)

      _ ->
        fail!("Expecting ',' delimiter", pos)
    end
  end

  @doc """
  Encode as Starlette's `JSONResponse` does. Maps encode in their own key
  order, so give an `Object` (or `object/1`) where order matters. Raises
  `ArgumentError` on `:nan` and the infinities (Python raises `ValueError`).
  """
  @spec encode!(term) :: binary
  def encode!(value), do: value |> encode_iodata() |> IO.iodata_to_binary()

  @doc """
  Encode as pydantic's `model_dump_json()` does, the way the SDK writes
  `base_state.json`, `meta.json` and event files: as `encode!/1`, but a
  float is written as pydantic-core writes it (`pydantic_float/1`).
  """
  @spec encode_pydantic!(term) :: binary
  def encode_pydantic!(value),
    do: value |> pydantic_floats() |> encode_iodata() |> IO.iodata_to_binary()

  defp pydantic_floats(%Object{pairs: pairs}),
    do: %Object{pairs: Enum.map(pairs, fn {k, v} -> {k, pydantic_floats(v)} end)}

  defp pydantic_floats(list) when is_list(list), do: Enum.map(list, &pydantic_floats/1)
  defp pydantic_floats(float) when is_float(float), do: {:raw_number, pydantic_float(float)}
  defp pydantic_floats(atom) when atom in [:nan, :inf, :neg_inf], do: nil
  defp pydantic_floats(other), do: other

  @doc """
  pydantic-core's JSON float: the shortest round-tripping digits, positional
  from 1e-5 up to (not including) 1e16, otherwise `d.dddde-X` / `de+X`
  (no zero padding): `1e-6`, `0.00001`, `1e+16`.
  """
  def pydantic_float(float) when is_float(float) do
    sign =
      if float < 0 or (float == 0.0 and <<float::float>> == <<-0.0::float>>), do: "-", else: ""

    {digits, exp} = shortest_digits(abs(float))

    text =
      if exp > -5 and exp <= 16 do
        positional(digits, exp)
      else
        {first, rest} = String.split_at(digits, 1)
        e = exp - 1
        mantissa = if rest == "", do: first, else: first <> "." <> rest
        mantissa <> "e" <> if(e < 0, do: "-", else: "+") <> Integer.to_string(abs(e))
      end

    sign <> text
  end

  @doc """
  Encode as `json.dump(value, f, indent=2)` does, the way the Python server
  writes its state files: ASCII only (`\\uXXXX` escapes, surrogate pairs
  above U+FFFF), `": "` after keys, two-space indents, `{}` and `[]` for
  empty containers, no trailing newline. NaN and the infinities are written
  as Python writes them (`NaN`, `Infinity`, `-Infinity`).
  """
  @spec encode_indented!(term) :: binary
  def encode_indented!(value), do: value |> indented(0) |> IO.iodata_to_binary()

  @doc """
  Encode as `json.dumps(value)` does with its defaults: ASCII only,
  `", "` between items and `": "` after keys, on one line.
  """
  @spec encode_spaced!(term) :: binary
  def encode_spaced!(value), do: value |> spaced() |> IO.iodata_to_binary()

  @doc """
  Encode as `json.dumps(value, separators=(",", ":"))` does: ASCII only,
  compact, on one line.
  """
  @spec encode_ascii!(term) :: binary
  def encode_ascii!(value), do: value |> compact() |> IO.iodata_to_binary()

  defp compact(%Object{pairs: pairs}),
    do: [
      ?{,
      Enum.map_intersperse(pairs, ",", fn {k, v} ->
        [ascii_string(to_string(k)), ":", compact(v)]
      end),
      ?}
    ]

  defp compact(%{} = map) when not is_struct(map), do: compact(%Object{pairs: Map.to_list(map)})
  defp compact(list) when is_list(list), do: [?[, Enum.map_intersperse(list, ",", &compact/1), ?]]
  defp compact(value), do: indented(value, 0)

  defp spaced(%Object{pairs: pairs}),
    do: [
      ?{,
      Enum.map_intersperse(pairs, ", ", fn {k, v} ->
        [ascii_string(to_string(k)), ": ", spaced(v)]
      end),
      ?}
    ]

  defp spaced(%{} = map) when not is_struct(map), do: spaced(%Object{pairs: Map.to_list(map)})
  defp spaced(list) when is_list(list), do: [?[, Enum.map_intersperse(list, ", ", &spaced/1), ?]]
  defp spaced(value), do: indented(value, 0)

  defp indented(%Object{pairs: []}, _level), do: "{}"
  defp indented(%Object{pairs: pairs}, level), do: indented_pairs(pairs, level)

  defp indented(%{} = map, level) when not is_struct(map),
    do: indented(%Object{pairs: Map.to_list(map)}, level)

  defp indented([], _level), do: "[]"

  defp indented(list, level) when is_list(list) do
    pad = newline(level + 1)

    [?[, Enum.map_intersperse(list, ?,, &[pad, indented(&1, level + 1)]), newline(level), ?]]
  end

  defp indented(:nan, _), do: "NaN"
  defp indented(:inf, _), do: "Infinity"
  defp indented(:neg_inf, _), do: "-Infinity"
  defp indented(string, _) when is_binary(string), do: ascii_string(string)

  defp indented(atom, _) when is_atom(atom) and atom not in [nil, true, false],
    do: ascii_string(Atom.to_string(atom))

  defp indented(other, _), do: encode_iodata(other)

  defp indented_pairs(pairs, level) do
    pad = newline(level + 1)

    [
      ?{,
      Enum.map_intersperse(pairs, ?,, fn {k, v} ->
        [pad, ascii_string(to_string(k)), ": ", indented(v, level + 1)]
      end),
      newline(level),
      ?}
    ]
  end

  defp newline(level), do: [?\n | :binary.copy("  ", level)]

  # Python's ensure_ascii encoder: quote, backslash and the usual control
  # escapes; everything outside printable ASCII as \\uXXXX.
  defp ascii_string(string) do
    [?", for(<<c::utf8 <- string>>, do: ascii_char(c)), ?"]
  end

  defp ascii_char(c) when c in [?", ?\\, ?\n, ?\r, ?\t, ?\b, ?\f], do: escaped(c)
  defp ascii_char(c) when c >= 0x20 and c <= 0x7E, do: <<c>>

  defp ascii_char(c) when c > 0xFFFF do
    v = c - 0x10000
    [u4(0xD800 + Bitwise.bsr(v, 10)), u4(0xDC00 + Bitwise.band(v, 0x3FF))]
  end

  defp ascii_char(c), do: u4(c)

  defp u4(c),
    do: "\\u" <> String.pad_leading(Integer.to_string(c, 16) |> String.downcase(), 4, "0")

  @doc "An `Object` from ordered pairs; atom keys become strings."
  def object(pairs), do: %Object{pairs: Enum.map(pairs, fn {k, v} -> {to_string(k), v} end)}

  defp encode_iodata(%Object{pairs: pairs}), do: encode_pairs(pairs)
  defp encode_iodata(%{} = map) when not is_struct(map), do: encode_pairs(Map.to_list(map))

  defp encode_iodata(list) when is_list(list),
    do: [?[, Enum.map_intersperse(list, ?,, &encode_iodata/1), ?]]

  defp encode_iodata({:raw_number, text}), do: text
  defp encode_iodata(nil), do: "null"
  defp encode_iodata(true), do: "true"
  defp encode_iodata(false), do: "false"
  defp encode_iodata(int) when is_integer(int), do: Integer.to_string(int)
  defp encode_iodata(float) when is_float(float), do: float_repr(float)

  defp encode_iodata(atom) when atom in [:nan, :inf, :neg_inf],
    do:
      raise(
        ArgumentError,
        "Out of range float values are not JSON compliant: #{float_repr(atom)}"
      )

  defp encode_iodata(atom) when is_atom(atom), do: encode_string(Atom.to_string(atom))
  defp encode_iodata(string) when is_binary(string), do: encode_string(string)

  defp encode_pairs(pairs) do
    [
      ?{,
      Enum.map_intersperse(pairs, ?,, fn {k, v} ->
        [encode_string(to_string(k)), ?:, encode_iodata(v)]
      end),
      ?}
    ]
  end

  defp encode_string(string), do: [?", escape(string, string, 0, 0, []), ?"]

  # Python's ESCAPE table: quote, backslash and control characters only.
  defp escape(<<c, rest::binary>>, orig, start, len, acc) when c == ?" or c == ?\\ or c < 0x20 do
    acc = [acc, binary_part(orig, start, len), escaped(c)]
    escape(rest, orig, start + len + 1, 0, acc)
  end

  defp escape(<<_, rest::binary>>, orig, start, len, acc),
    do: escape(rest, orig, start, len + 1, acc)

  defp escape(<<>>, orig, start, len, acc), do: [acc, binary_part(orig, start, len)]

  defp escaped(?"), do: "\\\""
  defp escaped(?\\), do: "\\\\"
  defp escaped(?\n), do: "\\n"
  defp escaped(?\r), do: "\\r"
  defp escaped(?\t), do: "\\t"
  defp escaped(?\b), do: "\\b"
  defp escaped(?\f), do: "\\f"

  defp escaped(c),
    do: "\\u" <> String.pad_leading(Integer.to_string(c, 16) |> String.downcase(), 4, "0")

  @doc """
  Python's `repr` of a float: the shortest round-tripping digits, positional
  between 1e-4 and 1e16, otherwise `d.ddde+XX`.
  """
  def float_repr(:nan), do: "nan"
  def float_repr(:inf), do: "inf"
  def float_repr(:neg_inf), do: "-inf"

  def float_repr(float) when is_float(float) do
    sign =
      if float < 0 or (float == 0.0 and <<float::float>> == <<-0.0::float>>), do: "-", else: ""

    {digits, exp} = shortest_digits(abs(float))
    sign <> repr_digits(digits, exp)
  end

  # Digits "d1d2..." and decimal exponent `exp` such that the value is
  # 0.d1d2... * 10^exp.
  defp shortest_digits(+0.0), do: {"0", 1}

  defp shortest_digits(float) do
    [mantissa, exp] =
      case String.split(:erlang.float_to_binary(float, [:short]), "e") do
        [m, e] -> [m, String.to_integer(e)]
        [m] -> [m, 0]
      end

    [int, frac] = String.split(mantissa, ".")
    all = int <> frac
    trimmed_left = String.trim_leading(all, "0")
    leading_zeros = byte_size(all) - byte_size(trimmed_left)
    digits = String.trim_trailing(trimmed_left, "0")
    {digits, byte_size(int) - leading_zeros + exp}
  end

  defp repr_digits(digits, exp) when exp > -4 and exp <= 16, do: positional(digits, exp)

  defp repr_digits(digits, exp) do
    {first, rest} = String.split_at(digits, 1)
    e = exp - 1
    mantissa = if rest == "", do: first, else: first <> "." <> rest
    esign = if e < 0, do: "-", else: "+"
    mantissa <> "e" <> esign <> String.pad_leading(Integer.to_string(abs(e)), 2, "0")
  end

  defp positional(digits, exp) do
    n = byte_size(digits)

    cond do
      exp <= 0 -> "0." <> String.duplicate("0", -exp) <> digits
      exp >= n -> digits <> String.duplicate("0", exp - n) <> ".0"
      true -> binary_part(digits, 0, exp) <> "." <> binary_part(digits, exp, n - exp)
    end
  end
end
