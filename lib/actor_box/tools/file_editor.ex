defmodule ActorBox.Tools.FileEditor do
  @moduledoc """
  The `file_editor` tool (openhands-tools' `FileEditorExecutor` and
  `FileEditor`): `view`, `create`, `str_replace`, `insert` and `undo_edit`,
  with the SDK's output texts, errors and truncation.

  - Paths are Python `Path`s: `//` and `.` parts folded, a trailing slash
    dropped. A relative path is refused, with the workspace's
    `working_dir` suggested when the path exists under it.
  - A file is read as Python reads it in text mode: decoded (UTF-8, a
    UTF-8 file with a byte-order mark, else cp1252, else Latin-1) and with
    universal newlines (`\\r\\n` and `\\r` read as `\\n`). A file whose first
    line ends with `\\r\\n` is written back with `\\r\\n`; text the file's
    single-byte encoding cannot hold is written as UTF-8.
  - Writes are atomic: a `.<name>.<random>.tmp` beside the file (mode 0600,
    the file's mode copied when it exists), renamed into place; a symlink
    is written through.
  - Files over 10 MiB are refused, and so is a binary file (a known binary
    extension or signature, or binaryornot's decision tree on its first
    512 bytes: `ActorBox.Tools.BinaryCheck`) unless it decodes as text
    without control characters. Images (`.png`, `.jpg`, `.jpeg`,
    `.gif`, `.webp`, `.bmp`) are viewed as image content.
  - Output over 16,000 characters is cut in the middle with the SDK's
    notice (characters are code points, as in Python).
  - The undo history keeps the last 10 versions of each file, per editor
    (`key`: the conversation), in memory, as the SDK's executor keeps it
    for as long as the conversation is loaded.

  Not ported: charset_normalizer's guesses for files that are not UTF-8
  (Python may pick another single-byte codec for long files).
  """

  alias ActorBox.PyJSON

  @history __MODULE__.History
  @max_history 10
  @max_file_size 10 * 1024 * 1024
  @max_response 16_000
  @snippet 4
  @image_extensions ~w(.png .jpg .jpeg .gif .webp .bmp)
  @mime %{
    ".png" => "image/png",
    ".jpg" => "image/jpeg",
    ".jpeg" => "image/jpeg",
    ".gif" => "image/gif",
    ".webp" => "image/webp",
    ".bmp" => "image/bmp"
  }

  @text_notice "<response clipped><NOTE>Due to the max output limit, only part of this file has been shown to you. You should retry this tool after you have searched inside the file with `grep -n` in order to find the line numbers of what you are looking for.</NOTE>"
  @directory_notice "<response clipped><NOTE>Due to the max output limit, only part of this directory has been shown to you. You should use `ls -la` instead to view large directories incrementally.</NOTE>"
  @commands ~w(view create str_replace insert undo_edit)

  @doc "The history table, owned by a long-lived process."
  def create_table, do: :ets.new(@history, [:named_table, :public, :set])

  @doc "Forget an editor's undo history."
  def forget(key), do: :ets.match_delete(@history, {{key, :_}, :_})

  @doc """
  Run a validated `FileEditorAction` (a plaintext dump) in the editor
  `key` with the workspace `cwd`: the `FileEditorObservation` dump.
  """
  def run(action, cwd, key) do
    command = get(action, "command")

    try do
      execute(command, action, cwd, key)
    catch
      {:tool_error, message} -> error(command, message)
    end
  end

  defp get(%PyJSON.Object{} = o, k), do: PyJSON.Object.get(o, k)

  defp execute(command, action, cwd, key) do
    path = py_path(get(action, "path"))
    validate_path(command, path, cwd)

    case command do
      "view" ->
        view(path, get(action, "view_range"))

      "create" ->
        text = get(action, "file_text") || missing(command, "file_text")
        write_file(path, text)
        add_history(key, path, text)

        observation(command, "File created successfully at: #{path}",
          path: path,
          prev_exist: false,
          new_content: text
        )

      "str_replace" ->
        old = get(action, "old_str") || missing(command, "old_str")
        new = get(action, "new_str") || missing(command, "new_str")

        if new == old,
          do:
            invalid(
              "new_str",
              new,
              "No replacement was performed. `new_str` and `old_str` must be different."
            )

        str_replace(path, old, new, key)

      "insert" ->
        line = get(action, "insert_line") || missing(command, "insert_line")
        new = get(action, "new_str") || missing(command, "new_str")
        insert(path, line, new, key)

      "undo_edit" ->
        undo(path, key)

      other ->
        fail(
          "Unrecognized command #{other}. The allowed commands for FileEditor tool are: #{Enum.join(@commands, ", ")}"
        )
    end
  end

  defp missing(command, parameter),
    do: fail("Parameter `#{parameter}` is required for command: #{command}.")

  defp invalid(parameter, value, hint),
    do: fail("Invalid `#{parameter}` parameter: #{value}. #{hint}")

  defp fail(message), do: throw({:tool_error, message})

  ## Observations

  defp text_content(text), do: PyJSON.object(cache_prompt: false, type: "text", text: text)

  defp observation(command, content, fields) do
    content = if is_binary(content), do: [text_content(content)], else: content

    optional =
      [:path, :prev_exist, :old_content, :new_content]
      |> Enum.map(&{&1, Keyword.get(fields, &1, if(&1 == :prev_exist, do: true))})
      |> Enum.reject(fn {_, value} -> value == nil end)

    PyJSON.object(
      [content: content, is_error: Keyword.get(fields, :is_error, false), command: command] ++
        optional ++ [kind: "FileEditorObservation"]
    )
  end

  defp error(command, message),
    do:
      PyJSON.object(
        content: [text_content(message)],
        is_error: true,
        command: command,
        prev_exist: true,
        kind: "FileEditorObservation"
      )

  ## Paths

  @doc "`str(Path(text))` on POSIX."
  def py_path(""), do: "."

  def py_path(text) do
    root =
      cond do
        String.starts_with?(text, "//") and not String.starts_with?(text, "///") -> "//"
        String.starts_with?(text, "/") -> "/"
        true -> ""
      end

    parts = text |> String.split("/") |> Enum.reject(&(&1 in ["", "."]))

    case {root, parts} do
      {"", []} -> "."
      {root, parts} -> root <> Enum.join(parts, "/")
    end
  end

  defp absolute?(path) do
    value = py_strip(path)
    String.starts_with?(value, "/") or value == "~" or String.starts_with?(value, "~/")
  end

  # Path(base) / path.
  defp join(base, path) do
    if String.starts_with?(path, "/"),
      do: py_path(path),
      else: py_path(String.trim_trailing(base, "/") <> "/" <> path)
  end

  defp exists?(path), do: File.exists?(path)
  defp dir?(path), do: File.dir?(path)
  defp file?(path), do: File.regular?(path)

  defp validate_path(command, path, cwd) do
    if not absolute?(path) do
      suggestion =
        if cwd && exists?(join(cwd, path)),
          do: " Maybe you meant #{join(cwd, path)}?",
          else: ""

      invalid("path", path, "The path should be an absolute path." <> suggestion)
    end

    cond do
      command == "create" and exists?(path) ->
        invalid(
          "path",
          path,
          "File already exists at: #{path}. Cannot overwrite files using command `create`."
        )

      command != "create" and not exists?(path) ->
        invalid("path", path, "The path #{path} does not exist. Please provide a valid path.")

      true ->
        :ok
    end

    if file?(path) and not readable?(path),
      do: fail("File validation failed for #{path}: File is not readable (permission denied).")

    if command != "view" and dir?(path),
      do:
        invalid(
          "path",
          path,
          "The path #{path} is a directory and only the `view` command can be used on directories."
        )
  end

  defp readable?(path) do
    case File.open(path, [:read]) do
      {:ok, io} ->
        File.close(io)
        true

      _ ->
        false
    end
  end

  ## View

  defp view(path, view_range) do
    cond do
      dir?(path) -> view_directory(path, view_range)
      String.downcase(Path.extname(path)) in @image_extensions -> view_image(path)
      true -> view_file(path, view_range)
    end
  end

  defp view_directory(path, view_range) do
    if view_range not in [nil, []],
      do:
        invalid(
          "view_range",
          repr_list(view_range),
          "The `view_range` parameter is not allowed when `path` points to a directory."
        )

    case File.ls(path) do
      {:ok, names} ->
        hidden = Enum.count(names, &String.starts_with?(&1, "."))
        entries = [path | listing(path, names)]
        lines = Enum.map(entries, &entry(path, &1))

        msg =
          "Here's the files and directories up to 2 levels deep in #{path}, excluding hidden items:\n" <>
            Enum.join(lines, "\n")

        msg =
          if hidden > 0,
            do:
              msg <>
                "\n\n#{hidden} hidden files/directories in this directory are excluded. You can use 'ls -la #{path}' to see them.",
            else: msg

        observation("view", truncate(msg, @max_response, @directory_notice), path: path)

      {:error, reason} ->
        observation("view", os_error(reason, path), is_error: true, path: path)
    end
  end

  defp listing(path, names) do
    names
    |> Enum.sort()
    |> Enum.reject(&String.starts_with?(&1, "."))
    |> Enum.flat_map(fn name ->
      item = join(path, name)

      children =
        if dir?(item) do
          case File.ls(item) do
            {:ok, inner} ->
              inner
              |> Enum.sort()
              |> Enum.reject(&String.starts_with?(&1, "."))
              |> Enum.map(&join(item, &1))

            _ ->
              []
          end
        else
          []
        end

      [item | children]
    end)
  end

  defp entry(root, entry) do
    display = if entry == root, do: root, else: root <> "/" <> Path.relative_to(entry, root)
    if dir?(entry), do: display <> "/", else: display
  end

  defp view_image(path) do
    case File.read(path) do
      {:ok, bytes} ->
        mime = Map.get(@mime, String.downcase(Path.extname(path)), "image/png")

        content = [
          text_content("Image file #{path} read successfully. Displaying image content."),
          PyJSON.object(
            cache_prompt: false,
            type: "image",
            image_urls: ["data:#{mime};base64,#{Base.encode64(bytes)}"]
          )
        ]

        observation("view", content, path: path)

      {:error, reason} ->
        fail("Failed to read image file #{path}: #{os_error(reason, path)}")
    end
  end

  defp view_file(path, view_range) do
    validate_file(path)
    text = read_file(path)
    lines = split_lines(text)
    num_lines = length(lines)

    if view_range in [nil, []] do
      observation("view", make_output(text, path, 1), path: path)
    else
      if length(view_range) != 2 or not Enum.all?(view_range, &is_integer/1),
        do: invalid("view_range", repr_list(view_range), "It should be a list of two integers.")

      [start_line, end_line] = view_range

      if start_line < 1 or start_line > num_lines,
        do:
          invalid(
            "view_range",
            repr_list(view_range),
            "Its first element `#{start_line}` should be within the range of lines of the file: [1, #{num_lines}]."
          )

      {end_line, warning} =
        cond do
          end_line == -1 ->
            {num_lines, nil}

          end_line > num_lines ->
            {num_lines,
             "We only show up to #{num_lines} since there're only #{num_lines} lines in this file."}

          true ->
            {end_line, nil}
        end

      if end_line < start_line,
        do:
          invalid(
            "view_range",
            repr_list(view_range),
            "Its second element `#{end_line}` should be greater than or equal to the first element `#{start_line}`."
          )

      output = make_output(slice_lines(lines, start_line, end_line), path, start_line)
      output = if warning, do: "NOTE: #{warning}\n#{output}", else: output
      observation("view", output, path: path)
    end
  end

  defp repr_list(list), do: "[" <> Enum.map_join(list, ", ", &py_repr/1) <> "]"
  defp py_repr(value) when is_binary(value), do: "'" <> value <> "'"
  defp py_repr(true), do: "True"
  defp py_repr(false), do: "False"
  defp py_repr(nil), do: "None"
  defp py_repr(value), do: to_string(value)

  ## Edits

  defp str_replace(path, old, new, key) do
    validate_file(path)
    content = read_file(path)

    {old, starts} =
      case occurrences(content, old) do
        [] ->
          stripped = py_strip(old)

          case occurrences(content, stripped) do
            [] ->
              fail(
                "No replacement was performed, old_str `#{stripped}` did not appear verbatim in #{path}."
              )

            starts ->
              {stripped, starts}
          end

        starts ->
          {old, starts}
      end

    case starts do
      [idx] ->
        line = line_of(content, idx)

        new_content =
          binary_part(content, 0, idx) <>
            new <>
            binary_part(content, idx + byte_size(old), byte_size(content) - idx - byte_size(old))

        write_file(path, new_content)
        add_history(key, path, content)

        start_line = max(0, line - @snippet)
        end_line = line + @snippet + count_newlines(new)
        snippet = path |> read_file() |> split_lines() |> slice_lines(start_line + 1, end_line)

        message =
          "The file #{path} has been edited. " <>
            make_output(snippet, "a snippet of #{path}", start_line + 1) <>
            "Review the changes and make sure they are as expected. Edit the file again if necessary."

        observation("str_replace", message,
          path: path,
          old_content: content,
          new_content: new_content
        )

      starts ->
        lines = starts |> Enum.map(&line_of(content, &1)) |> Enum.uniq() |> Enum.sort()

        fail(
          "No replacement was performed. Multiple occurrences of old_str `#{old}` in lines #{repr_list(lines)}. Please ensure it is unique."
        )
    end
  end

  # Every start (a byte offset), overlaps included, as str.find walks.
  defp occurrences(text, "") do
    {offsets, _} =
      text
      |> String.codepoints()
      |> Enum.map_reduce(0, fn cp, offset -> {offset, offset + byte_size(cp)} end)

    offsets ++ [byte_size(text)]
  end

  defp occurrences(text, needle), do: occurrences(text, needle, 0, [])

  defp occurrences(text, needle, from, acc) when from <= byte_size(text) do
    case :binary.match(text, needle, scope: {from, byte_size(text) - from}) do
      {idx, _} -> occurrences(text, needle, idx + 1, [idx | acc])
      :nomatch -> Enum.reverse(acc)
    end
  end

  defp occurrences(_text, _needle, _from, acc), do: Enum.reverse(acc)

  defp line_of(text, idx), do: count_newlines(binary_part(text, 0, idx)) + 1
  defp count_newlines(text), do: length(:binary.matches(text, "\n"))

  defp insert(path, insert_line, new, key) do
    validate_file(path)
    text = read_file(path)
    lines = split_lines(text)
    num_lines = length(lines)

    if insert_line < 0 or insert_line > num_lines,
      do:
        invalid(
          "insert_line",
          insert_line,
          "It should be within the range of allowed values: [0, #{num_lines}]"
        )

    new_lines = String.split(new, "\n")
    {head, tail} = Enum.split(lines, insert_line)

    head =
      case List.last(head) do
        nil ->
          head

        last ->
          if String.ends_with?(last, "\n"),
            do: head,
            else: List.replace_at(head, -1, last <> "\n")
      end

    write_file(path, Enum.join(head ++ Enum.map(new_lines, &(&1 <> "\n")) ++ tail))

    start_line = max(0, insert_line - @snippet)

    end_line =
      min(num_lines + length(new_lines), insert_line + @snippet + length(new_lines))

    written = read_file(path)
    snippet = written |> split_lines() |> slice_lines(start_line + 1, end_line)
    add_history(key, path, text)

    message =
      "The file #{path} has been edited. " <>
        make_output(snippet, "a snippet of the edited file", max(1, insert_line - @snippet + 1)) <>
        "Review the changes and make sure they are as expected (correct indentation, no duplicate lines, etc). Edit the file again if necessary."

    observation("insert", message, path: path, old_content: text, new_content: written)
  end

  defp undo(path, key) do
    current = read_file(path)

    case pop_history(key, path) do
      nil ->
        fail("No edit history found for #{path}.")

      old ->
        write_file(path, old)

        observation(
          "undo_edit",
          "Last edit to #{path} undone successfully. #{make_output(old, path)}",
          path: path,
          old_content: current,
          new_content: old
        )
    end
  end

  ## History

  defp add_history(key, path, text) do
    entries =
      case :ets.lookup(@history, {key, path}) do
        [{_, entries}] -> entries
        [] -> []
      end

    :ets.insert(@history, {{key, path}, Enum.take(entries ++ [text], -@max_history)})
  end

  defp pop_history(key, path) do
    case :ets.lookup(@history, {key, path}) do
      [{_, [_ | _] = entries}] ->
        :ets.insert(@history, {{key, path}, Enum.drop(entries, -1)})
        List.last(entries)

      _ ->
        nil
    end
  end

  ## Output

  @doc false
  def make_output(snippet, description, start_line \\ 1) do
    snippet = truncate(snippet, @max_response, @text_notice)
    lines = String.split(snippet, "\n")
    lines = if List.last(lines) == "", do: Enum.drop(lines, -1), else: lines

    numbered =
      lines
      |> Enum.with_index(start_line)
      |> Enum.map_join("\n", fn {line, i} ->
        String.pad_leading(Integer.to_string(i), 6) <> "\t" <> line
      end)

    "Here's the result of running `cat -n` on #{description}:\n" <>
      if(numbered == "", do: "", else: numbered <> "\n")
  end

  @doc """
  `maybe_truncate(content, truncate_after, notice)`: the middle cut out,
  head and tail kept, lengths in code points.
  """
  def truncate(content, limit, notice) do
    length = cp_length(content)
    notice_length = cp_length(notice)

    cond do
      length <= limit ->
        content

      notice_length >= limit ->
        cp_slice(notice, 0, limit)

      true ->
        available = limit - notice_length
        head = div(available, 2) + rem(available, 2)
        tail = available - head

        cp_slice(content, 0, head) <>
          notice <>
          if(tail > 0, do: cp_slice(content, length - tail, tail), else: "")
    end
  end

  @doc "The number of code points of a UTF-8 binary."
  def cp_length(text) do
    continuation =
      for <<byte <- text>>, Bitwise.band(byte, 0xC0) == 0x80, reduce: 0, do: (n -> n + 1)

    byte_size(text) - continuation
  end

  @doc false
  def cp_slice(text, start, count) do
    from = cp_offset(text, start)
    to = cp_offset(text, start + count)
    binary_part(text, from, to - from)
  end

  defp cp_offset(text, n), do: cp_offset(text, n, 0)
  defp cp_offset(_text, 0, offset), do: offset

  defp cp_offset(text, _n, offset) when offset >= byte_size(text), do: byte_size(text)

  defp cp_offset(text, n, offset) do
    <<byte>> = binary_part(text, offset, 1)

    size =
      cond do
        byte < 0x80 -> 1
        byte >= 0xF0 -> 4
        byte >= 0xE0 -> 3
        true -> 2
      end

    cp_offset(text, n - 1, offset + size)
  end

  # Lines as Python's text-mode file iterates them: each with its "\n".
  defp split_lines(""), do: []

  defp split_lines(text) do
    parts = String.split(text, "\n")
    {init, [last]} = Enum.split(parts, -1)
    lines = Enum.map(init, &(&1 <> "\n"))
    if last == "", do: lines, else: lines ++ [last]
  end

  defp slice_lines(lines, start_line, end_line) do
    lines
    |> Enum.slice(max(start_line - 1, 0), max(end_line - max(start_line, 1) + 1, 0))
    |> Enum.join()
  end

  ## Reading and writing

  @doc false
  def validate_file(path) do
    if exists?(path) and file?(path) do
      {:ok, %File.Stat{size: size}} = File.stat(path)

      if size > @max_file_size do
        mb = :erlang.float_to_binary(size / 1024 / 1024, decimals: 1)

        fail(
          "File validation failed for #{path}: File is too large (#{mb}MB). Maximum allowed size is 10MB."
        )
      end

      extension = String.downcase(Path.extname(path))

      if binary?(path) and extension not in @image_extensions and not clean_text?(path),
        do:
          fail(
            "File validation failed for #{path}: File appears to be binary and this file type cannot be read or edited by this tool."
          )
    end

    :ok
  end

  defp binary?(path), do: ActorBox.Tools.BinaryCheck.binary_file?(path)

  defp clean_text?(path) do
    case File.read(path) do
      {:ok, bytes} -> not control?(bytes) and match?({:ok, _}, decode(bytes, encoding(bytes)))
      _ -> false
    end
  end

  # Control bytes no text has ([\\x00-\\x08\\x0e-\\x1f\\x7f], the same
  # in every candidate codec).
  defp control?(bytes) do
    for <<byte <- bytes>>, reduce: false do
      acc -> acc or byte <= 8 or (byte >= 0x0E and byte <= 0x1F) or byte == 0x7F
    end
  end

  # EncodingManager.get_encoding without charset_normalizer: a BOM is
  # utf-8-sig; then the first of UTF-8, cp1252 and Latin-1 that decodes the
  # file without control characters; else UTF-8.
  defp encoding(<<0xEF, 0xBB, 0xBF, _::binary>>), do: :utf8_sig

  defp encoding(bytes) do
    cond do
      control?(bytes) -> :utf8
      String.valid?(bytes) -> :utf8
      match?({:ok, _}, decode(bytes, :cp1252)) -> :cp1252
      true -> :latin1
    end
  end

  defp read_file(path) do
    validate_file(path)

    with {:ok, bytes} <- File.read(path),
         {:ok, text} <- decode(bytes, encoding(bytes)) do
      text |> String.replace("\r\n", "\n") |> String.replace("\r", "\n")
    else
      {:error, :decode, message} ->
        fail("Ran into #{message} while trying to read #{path}")

      {:error, reason} ->
        fail("Ran into #{os_error(reason, path)} while trying to read #{path}")
    end
  end

  defp decode(<<0xEF, 0xBB, 0xBF, rest::binary>>, :utf8_sig), do: decode(rest, :utf8)
  defp decode(bytes, :utf8_sig), do: decode(bytes, :utf8)

  defp decode(bytes, :utf8) do
    if String.valid?(bytes),
      do: {:ok, bytes},
      else: {:error, :decode, "'utf-8' codec can't decode the file"}
  end

  defp decode(bytes, :latin1), do: {:ok, :unicode.characters_to_binary(bytes, :latin1)}

  defp decode(bytes, :cp1252) do
    chars = for <<byte <- bytes>>, do: cp1252(byte)

    if Enum.any?(chars, &is_nil/1),
      do: {:error, :decode, "'charmap' codec can't decode the file"},
      else: {:ok, List.to_string(chars)}
  end

  @cp1252 %{
    0x80 => 0x20AC,
    0x82 => 0x201A,
    0x83 => 0x0192,
    0x84 => 0x201E,
    0x85 => 0x2026,
    0x86 => 0x2020,
    0x87 => 0x2021,
    0x88 => 0x02C6,
    0x89 => 0x2030,
    0x8A => 0x0160,
    0x8B => 0x2039,
    0x8C => 0x0152,
    0x8E => 0x017D,
    0x91 => 0x2018,
    0x92 => 0x2019,
    0x93 => 0x201C,
    0x94 => 0x201D,
    0x95 => 0x2022,
    0x96 => 0x2013,
    0x97 => 0x2014,
    0x98 => 0x02DC,
    0x99 => 0x2122,
    0x9A => 0x0161,
    0x9B => 0x203A,
    0x9C => 0x0153,
    0x9E => 0x017E,
    0x9F => 0x0178
  }
  @cp1252_back Map.new(@cp1252, fn {k, v} -> {v, k} end)

  @doc false
  # The code point of a cp1252 byte, nil for the five it leaves undefined.
  def cp1252(byte) when byte < 0x80 or byte >= 0xA0, do: byte
  def cp1252(byte), do: Map.get(@cp1252, byte)

  defp encode(text, :utf8), do: {:ok, text}
  defp encode(text, :utf8_sig), do: {:ok, <<0xEF, 0xBB, 0xBF>> <> text}

  defp encode(text, :latin1) do
    chars = String.to_charlist(text)
    if Enum.all?(chars, &(&1 < 256)), do: {:ok, :erlang.list_to_binary(chars)}, else: :error
  end

  defp encode(text, :cp1252) do
    bytes =
      Enum.map(String.to_charlist(text), fn
        c when c < 0x80 or (c >= 0xA0 and c < 0x100) -> c
        c -> Map.get(@cp1252_back, c)
      end)

    if Enum.any?(bytes, &is_nil/1), do: :error, else: {:ok, :erlang.list_to_binary(bytes)}
  end

  defp write_file(path, text) do
    validate_file(path)
    target = if symlink?(path), do: resolve_link(path), else: path

    encoding =
      case File.read(target) do
        {:ok, bytes} -> encoding(bytes)
        _ -> :utf8
      end

    text = if crlf?(target), do: String.replace(text, "\n", "\r\n"), else: text

    bytes =
      case encode(text, encoding) do
        {:ok, bytes} -> bytes
        :error -> text
      end

    tmp = Path.join(Path.dirname(target), ".#{Path.basename(target)}.#{random_name()}.tmp")

    result =
      with :ok <- File.write(tmp, bytes, [:exclusive]),
           :ok <- File.chmod(tmp, mode(target)),
           :ok <- File.rename(tmp, target) do
        :ok
      end

    case result do
      :ok ->
        :ok

      {:error, reason} ->
        File.rm(tmp)
        fail("Ran into #{os_error(reason, tmp)} while trying to write to #{path}")
    end
  end

  defp mode(path) do
    case File.stat(path) do
      {:ok, %File.Stat{mode: mode}} -> Bitwise.band(mode, 0o7777)
      _ -> 0o600
    end
  end

  defp symlink?(path), do: match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path))

  defp resolve_link(path) do
    case :file.read_link_all(String.to_charlist(path)) do
      {:ok, target} -> Path.expand(to_string(target), Path.dirname(path))
      _ -> path
    end
  end

  defp crlf?(path) do
    # The first line as bytes: Erlang's line reads drop the CR of a CRLF.
    case File.read(path) do
      {:ok, bytes} ->
        case :binary.match(bytes, "\n") do
          {at, 1} when at > 0 -> :binary.at(bytes, at - 1) == ?\r
          _ -> false
        end

      _ ->
        false
    end
  end

  defp random_name do
    alphabet = ~c"abcdefghijklmnopqrstuvwxyz0123456789_"
    for _ <- 1..8, into: "", do: <<Enum.random(alphabet)>>
  end

  defp os_error(reason, path) do
    {errno, text} =
      case reason do
        :enoent -> {2, "No such file or directory"}
        :eacces -> {13, "Permission denied"}
        :enotdir -> {20, "Not a directory"}
        :eisdir -> {21, "Is a directory"}
        :eexist -> {17, "File exists"}
        :enospc -> {28, "No space left on device"}
        other -> {0, to_string(:file.format_error(other))}
      end

    "[Errno #{errno}] #{text}: '#{path}'"
  end

  # str.strip(): Python's whitespace.
  @py_space [?\t, ?\n, 0x0B, 0x0C, ?\r, 0x1C, 0x1D, 0x1E, 0x1F, ?\s, 0x85, 0xA0, 0x1680] ++
              Enum.to_list(0x2000..0x200A) ++ [0x2028, 0x2029, 0x202F, 0x205F, 0x3000]

  @doc false
  def py_strip(text) do
    text
    |> String.to_charlist()
    |> Enum.drop_while(&(&1 in @py_space))
    |> Enum.reverse()
    |> Enum.drop_while(&(&1 in @py_space))
    |> Enum.reverse()
    |> List.to_string()
  end
end
