defmodule ActorBox.Files.Form do
  @moduledoc """
  A form request body, read as Starlette's `request.form()` reads it (with
  python-multipart), before authentication as FastAPI does.

  `multipart/form-data` is parsed as it streams in: a part with a
  `filename` is written to a temporary file, any other part is a text field
  (at most 1 MiB, decoded with the body's charset, Latin-1 when that
  fails). The parser follows python-multipart's state machine where it
  decides between a parse error and a quiet result: CR and LF before the
  first boundary are skipped up to the next `-`, anything else there is an
  error; header names must be HTTP tokens (eight headers per part, each at
  most 4,224 bytes); a part ends only at a full boundary, so a part cut off
  by the end of the body is dropped; the epilogue is ignored.

  Errors are the 400 details the Python server answers: Starlette's own
  messages (`Missing boundary in multipart.`, a part without a `name`, too
  many files or fields, a field over 1 MiB) or, for anything
  python-multipart refuses, FastAPI's `There was an error parsing the body`.

  `application/x-www-form-urlencoded` bodies are decoded as text fields.
  Any other content type is an empty form, the body unread.

  Items are `{name, {:file, path, size, filename}}` or `{name, {:field, text}}` in
  body order; `cleanup/1` removes the temporary files.
  """

  import Plug.Conn

  @parse_error "There was an error parsing the body"
  @max_part_size 1024 * 1024
  @max_header_count 8
  @max_header_size 4096 + 128
  @max_files 1000
  @max_fields 1000
  @token ~c"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789!#$%&'*+-.^_`|~"

  @doc "Read the form: `{:ok, items, conn}` or `{:error, detail, conn}`."
  def read(conn) do
    content_type = conn |> get_req_header("content-type") |> List.first()

    case parse_options_header(content_type) do
      {"multipart/form-data", params} ->
        case Map.fetch(params, "boundary") do
          {:ok, boundary} -> multipart(conn, boundary, Map.get(params, "charset", "utf-8"))
          :error -> {:error, "Missing boundary in multipart.", conn}
        end

      {"application/x-www-form-urlencoded", _} ->
        {body, conn} = read_all(conn, [])

        items =
          body
          |> URI.query_decoder(:www_form)
          |> Enum.map(fn {k, v} ->
            {String.replace_invalid(k), {:field, String.replace_invalid(v)}}
          end)

        {:ok, items, conn}

      _ ->
        {:ok, [], conn}
    end
  end

  @doc "Remove the temporary files of `items`."
  def cleanup(items) when is_list(items) do
    for {_, {:file, path, _, _}} <- items, do: File.rm(path)
    :ok
  end

  def cleanup(_), do: :ok

  defp read_all(conn, acc) do
    case read_body(conn, length: 8_000_000) do
      {:ok, chunk, conn} -> {IO.iodata_to_binary([acc, chunk]), conn}
      {:more, chunk, conn} -> read_all(conn, [acc, chunk])
    end
  end

  ## Content-Type and Content-Disposition parameters

  @doc """
  python-multipart's `parse_options_header`: the value and its parameters
  (lower-case names; quotes and their escapes removed; `name*` forms
  ignored). Works on the header's bytes.
  """
  def parse_options_header(value) when value in [nil, ""], do: {"", %{}}

  def parse_options_header(value) do
    if String.contains?(value, ";") do
      [ctype | segments] = parseparam(value)

      options =
        Enum.reduce(segments, %{}, fn segment, acc ->
          {key, val} =
            case :binary.split(segment, "=") do
              [key, val] -> {key, val}
              [key] -> {key, ""}
            end

          if String.contains?(key, "*") do
            acc
          else
            Map.put(acc, key, option_value(key, unquote_value(val)))
          end
        end)

      {ctype, options}
    else
      {value |> ascii_trim() |> ascii_downcase(), %{}}
    end
  end

  defp unquote_value(<<?", _::binary>> = val) when byte_size(val) >= 2 do
    if :binary.last(val) == ?" do
      val
      |> binary_part(1, byte_size(val) - 2)
      |> String.replace("\\\\", "\\")
      |> String.replace("\\\"", "\"")
    else
      val
    end
  end

  defp unquote_value(val), do: val

  # The IE6 workaround: a full Windows path sent as the file name.
  defp option_value("filename", val) do
    if binary_part_at(val, 1, 2) == ":\\" or binary_part_at(val, 0, 2) == "\\\\",
      do: val |> String.split("\\") |> List.last(),
      else: val
  end

  defp option_value(_key, val), do: val

  defp binary_part_at(bin, start, len) do
    if byte_size(bin) >= start + len, do: binary_part(bin, start, len), else: nil
  end

  # `email.message._parseparam`, as python-multipart vendors it.
  defp parseparam(value) do
    s = ";" <> value
    parseparam(s, 0, [])
  end

  defp parseparam(s, start, acc) do
    if find(s, ";", start) == start do
      start = start + 1
      finish = find(s, ";", start)
      finish = balance(s, start, finish, 0)
      finish = if finish < 0, do: byte_size(s), else: finish

      field =
        case find(s, "=", start, finish) do
          -1 ->
            binary_part(s, start, finish - start)

          i ->
            name = s |> binary_part(start, i - start) |> ascii_rtrim() |> ascii_downcase()
            name <> "=" <> (s |> binary_part(i + 1, finish - i - 1) |> ascii_ltrim())
        end

      parseparam(s, finish, [ascii_trim(field) | acc])
    else
      Enum.reverse(acc)
    end
  end

  defp balance(s, ind, finish, diff) when finish > 0 do
    diff = diff + count(s, "\"", ind, finish) - count(s, "\\\"", ind, finish)

    if rem(diff, 2) == 0,
      do: finish,
      else: balance(s, finish, find(s, ";", finish + 1), diff)
  end

  defp balance(_s, _ind, finish, _diff), do: finish

  defp find(s, pattern, start, finish \\ nil) do
    finish = finish || byte_size(s)

    if start > finish do
      -1
    else
      case :binary.match(s, pattern, scope: {start, finish - start}) do
        {pos, _} -> pos
        :nomatch -> -1
      end
    end
  end

  defp count(s, pattern, start, finish) when finish > start,
    do: length(:binary.matches(s, pattern, scope: {start, finish - start}))

  defp count(_s, _pattern, _start, _finish), do: 0

  @ws ~c" \t\n\r\v\f"
  defp ascii_trim(s), do: s |> ascii_ltrim() |> ascii_rtrim()
  defp ascii_ltrim(<<c, rest::binary>>) when c in @ws, do: ascii_ltrim(rest)
  defp ascii_ltrim(s), do: s

  defp ascii_rtrim(s) do
    case s do
      "" ->
        ""

      _ ->
        if :binary.last(s) in @ws, do: ascii_rtrim(binary_part(s, 0, byte_size(s) - 1)), else: s
    end
  end

  defp ascii_downcase(s), do: for(<<c <- s>>, into: "", do: <<downcase(c)>>)
  defp downcase(c) when c in ?A..?Z, do: c + 32
  defp downcase(c), do: c

  ## multipart/form-data

  defp multipart(conn, boundary, charset) do
    state = %{
      phase: :start,
      buf: "",
      boundary: "--" <> boundary,
      delim: "\r\n--" <> boundary,
      charset: charset,
      part: nil,
      headers: 0,
      items: [],
      files: 0,
      fields: 0
    }

    stream(conn, state)
  end

  defp stream(conn, state) do
    {status, chunk, conn} = read_body(conn, length: 8_000_000)

    case feed(%{state | buf: state.buf <> chunk}, status == :ok) do
      {:ok, state} when status == :more ->
        stream(conn, state)

      {:ok, state} ->
        close_part(state.part, false)
        {:ok, Enum.reverse(state.items), conn}

      {:error, detail, state} ->
        close_part(state.part, true)
        cleanup(state.items)
        {:error, detail, drain(conn)}
    end
  end

  defp drain(conn) do
    case read_body(conn, length: 8_000_000) do
      {:ok, _, conn} -> conn
      {:more, _, conn} -> drain(conn)
    end
  end

  # A part cut off by the end of the body is dropped, its file removed.
  defp close_part(%{file: {io, path}}, _error) do
    File.close(io)
    File.rm(path)
  end

  defp close_part(_part, _error), do: :ok

  # Process as much of the buffer as can be decided; `eof` when no more
  # data will come.
  defp feed(%{phase: :end} = state, _eof), do: {:ok, %{state | buf: ""}}

  defp feed(%{phase: :start, buf: <<c, _::binary>> = buf} = state, eof) when c in [?\r, ?\n] do
    case :binary.match(buf, "-") do
      {pos, _} ->
        feed(
          %{state | phase: :start_boundary, buf: binary_part(buf, pos, byte_size(buf) - pos)},
          eof
        )

      :nomatch ->
        {:ok, %{state | buf: ""}}
    end
  end

  defp feed(%{phase: :start, buf: ""} = state, _eof), do: {:ok, state}
  defp feed(%{phase: :start} = state, eof), do: feed(%{state | phase: :start_boundary}, eof)

  defp feed(%{phase: :start_boundary, buf: buf, boundary: boundary} = state, eof) do
    size = byte_size(boundary)
    seen = min(byte_size(buf), size)

    cond do
      binary_part(buf, 0, seen) != binary_part(boundary, 0, seen) ->
        error(state)

      byte_size(buf) < size + 2 ->
        if eof and byte_size(buf) > size and :binary.at(buf, size) not in [?\r, ?-],
          do: error(state),
          else: {:ok, state}

      true ->
        rest = binary_part(buf, size + 2, byte_size(buf) - size - 2)

        case binary_part(buf, size, 2) do
          "\r\n" -> feed(begin_part(%{state | buf: rest}), eof)
          "--" -> {:ok, %{state | phase: :end, buf: ""}}
          _ -> error(state)
        end
    end
  end

  defp feed(%{phase: :headers, buf: buf} = state, eof) do
    case :binary.match(buf, "\r") do
      {0, _} ->
        cond do
          byte_size(buf) < 2 -> {:ok, state}
          :binary.at(buf, 1) != ?\n -> error(state)
          true -> headers_finished(%{state | buf: binary_part(buf, 2, byte_size(buf) - 2)}, eof)
        end

      {pos, _} ->
        line = binary_part(buf, 0, pos)

        with :ok <- count_header(state),
             {:ok, field, value} <- header_line(line) do
          cond do
            byte_size(buf) < pos + 2 ->
              {:ok, state}

            :binary.at(buf, pos + 1) != ?\n ->
              error(state)

            true ->
              part = add_header(state.part, field, value)
              rest = binary_part(buf, pos + 2, byte_size(buf) - pos - 2)
              feed(%{state | buf: rest, part: part, headers: state.headers + 1}, eof)
          end
        else
          _ -> error(state)
        end

      :nomatch ->
        # A header still coming: refuse it as soon as it cannot be valid.
        if buf != "" and (count_header(state) != :ok or not partial_header_ok?(buf)),
          do: error(state),
          else: {:ok, state}
    end
  end

  defp feed(%{phase: :data, buf: buf, delim: delim} = state, eof) do
    dsize = byte_size(delim)

    case :binary.match(buf, delim) do
      {pos, _} ->
        after_pos = pos + dsize

        if byte_size(buf) < after_pos + 2 do
          if eof, do: {:ok, state}, else: keep_tail(state, pos)
        else
          case binary_part(buf, after_pos, 2) do
            "\r\n" ->
              with {:ok, state} <- part_data(state, binary_part(buf, 0, pos)),
                   {:ok, state} <- end_part(state) do
                rest = binary_part(buf, after_pos + 2, byte_size(buf) - after_pos - 2)
                feed(begin_part(%{state | buf: rest}), eof)
              end

            "--" ->
              with {:ok, state} <- part_data(state, binary_part(buf, 0, pos)),
                   {:ok, state} <- end_part(state) do
                {:ok, %{state | phase: :end, buf: ""}}
              end

            _ ->
              with {:ok, state} <- part_data(state, binary_part(buf, 0, pos + 1)) do
                feed(%{state | buf: binary_part(buf, pos + 1, byte_size(buf) - pos - 1)}, eof)
              end
          end
        end

      :nomatch ->
        keep = min(byte_size(buf), dsize + 1)

        if eof,
          do: {:ok, state},
          else: keep_tail(state, byte_size(buf) - keep)
    end
  end

  # Emit the data before `upto`, keeping the rest (a possible boundary).
  defp keep_tail(state, upto) do
    buf = state.buf

    with {:ok, state} <- part_data(state, binary_part(buf, 0, upto)) do
      {:ok, %{state | buf: binary_part(buf, upto, byte_size(buf) - upto)}}
    end
  end

  defp error(state), do: {:error, @parse_error, state}

  defp begin_part(state),
    do: %{state | phase: :headers, headers: 0, part: %{disposition: nil, file: nil, data: []}}

  defp count_header(%{headers: n}) when n >= @max_header_count, do: :too_many
  defp count_header(_state), do: :ok

  defp header_line(line) do
    case :binary.split(line, ":") do
      [field, value] when field != "" and byte_size(line) <= @max_header_size ->
        if token?(field), do: {:ok, field, strip_spaces(value)}, else: :error

      _ ->
        :error
    end
  end

  defp partial_header_ok?(buf) do
    case :binary.split(buf, ":") do
      [field, _value] -> field != "" and token?(field) and byte_size(buf) <= @max_header_size
      [field] -> token?(field) and byte_size(field) <= @max_header_size
    end
  end

  defp token?(field), do: for(<<c <- field>>, reduce: true, do: (acc -> acc and c in @token))

  defp strip_spaces(<<" ", rest::binary>>), do: strip_spaces(rest)
  defp strip_spaces(value), do: value

  defp add_header(part, field, value) do
    if ascii_downcase(field) == "content-disposition",
      do: %{part | disposition: value},
      else: part
  end

  # Starlette's on_headers_finished.
  defp headers_finished(state, eof) do
    {_, options} = parse_options_header(state.part.disposition)

    case Map.fetch(options, "name") do
      :error ->
        {:error, ~s(The Content-Disposition header field "name" must be provided.), state}

      {:ok, raw_name} ->
        name = decode(raw_name, state.charset)

        cond do
          Map.has_key?(options, "filename") and state.files + 1 > @max_files ->
            {:error, "Too many files. Maximum number of files is #{@max_files}.", state}

          Map.has_key?(options, "filename") ->
            path = temp_path()
            {:ok, io} = File.open(path, [:write, :raw, :binary])
            filename = decode(Map.fetch!(options, "filename"), state.charset)

            part =
              %{state.part | file: {io, path}}
              |> Map.put(:name, name)
              |> Map.put(:filename, filename)
              |> Map.put(:size, 0)

            feed(%{state | phase: :data, part: part, files: state.files + 1}, eof)

          state.fields + 1 > @max_fields ->
            {:error, "Too many fields. Maximum number of fields is #{@max_fields}.", state}

          true ->
            part = state.part |> Map.put(:name, name) |> Map.put(:size, 0)
            feed(%{state | phase: :data, part: part, fields: state.fields + 1}, eof)
        end
    end
  end

  defp part_data(state, ""), do: {:ok, state}

  defp part_data(%{part: %{file: {io, _}} = part} = state, data) do
    :ok = IO.binwrite(io, data)
    {:ok, %{state | part: %{part | size: part.size + byte_size(data)}}}
  end

  defp part_data(%{part: part} = state, data) do
    if part.size + byte_size(data) > @max_part_size do
      {:error, "Part exceeded maximum size of #{div(@max_part_size, 1024)}KB.", state}
    else
      {:ok, %{state | part: %{part | data: [part.data, data], size: part.size + byte_size(data)}}}
    end
  end

  defp end_part(%{part: %{file: {io, path}} = part} = state) do
    File.close(io)

    {:ok,
     %{
       state
       | part: nil,
         items: [{part.name, {:file, path, part.size, part.filename}} | state.items]
     }}
  end

  defp end_part(%{part: part} = state) do
    text = decode(IO.iodata_to_binary(part.data), state.charset)
    {:ok, %{state | part: nil, items: [{part.name, {:field, text}} | state.items]}}
  end

  # `_user_safe_decode`: the charset, Latin-1 when that fails. UTF-8 is the
  # only charset decoded as such; any other is read as Latin-1.
  defp decode(bytes, charset) do
    if ascii_downcase(charset) in ["utf-8", "utf8", "utf_8"] and String.valid?(bytes),
      do: bytes,
      else: :unicode.characters_to_binary(bytes, :latin1)
  end

  defp temp_path do
    name = "actor-box-upload-" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
    Path.join(System.tmp_dir!(), name)
  end
end
