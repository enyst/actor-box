defmodule ActorBox.PyErrors do
  @moduledoc """
  Python's own wording for the errors the stores pass on to clients: a
  `json.JSONDecodeError` (`json.loads` on text) and pydantic's
  `str(ValidationError)`, which the profile and provider-connection stores
  put into their 400 answers verbatim.
  """

  alias ActorBox.PyJSON
  alias ActorBox.Settings.{Model, Validators}

  @doc """
  `json.loads(text)` on file text read as UTF-8: `{:ok, value}` or
  `{:error, message}` with `str(JSONDecodeError)`. A byte-order mark is
  refused, as Python refuses it in a `str`.
  """
  def json_loads(<<0xEF, 0xBB, 0xBF, _::binary>>),
    do: {:error, "Unexpected UTF-8 BOM (decode using utf-8-sig): line 1 column 1 (char 0)"}

  def json_loads(text) do
    case PyJSON.decode(text) do
      {:ok, value} -> {:ok, value}
      {:error, %PyJSON.DecodeError{} = error} -> {:error, json_error(text, error)}
      {:error, :encoding} -> {:error, :encoding}
    end
  end

  @doc "`str(JSONDecodeError)`: `msg: line L column C (char P)`, P in characters."
  def json_error(text, %PyJSON.DecodeError{msg: msg, pos: pos}) do
    prefix = text |> String.codepoints() |> Enum.take(pos) |> Enum.join()
    line = prefix |> String.split("\n") |> length()

    column =
      case :binary.matches(prefix, "\n") do
        [] -> pos + 1
        matches -> pos - String.length(binary_part(prefix, 0, elem(List.last(matches), 0)))
      end

    "#{msg}: line #{line} column #{column} (char #{pos})"
  end

  @doc """
  `str(ValidationError)` for errors as `ActorBox.Settings.Model` reports
  them (`type`, `loc`, `msg`, `input`), under the model's `title`.
  """
  def validation_error(title, errors) do
    count = length(errors)
    version = Model.generated_from() |> PyJSON.Object.get("pydantic") |> minor_version()

    lines =
      Enum.map(errors, fn error ->
        loc = if error.loc == [], do: [], else: [Enum.map_join(error.loc, ".", &to_string/1)]
        input = Model.dump(error.input, :plaintext)

        loc ++
          [
            "  #{error.msg} [type=#{error.type}, input_value=#{truncate(Validators.py_repr(input))}, input_type=#{type_name(input)}]",
            "    For further information visit https://errors.pydantic.dev/#{version}/v/#{error.type}"
          ]
      end)

    Enum.join(
      [
        "#{count} validation error#{if count == 1, do: "", else: "s"} for #{title}"
        | List.flatten(lines)
      ],
      "\n"
    )
  end

  defp minor_version(version), do: version |> String.split(".") |> Enum.take(2) |> Enum.join(".")

  # pydantic-core shortens an input repr over 50 bytes (UTF-8) to its
  # first 25 and last 24 bytes, each cut back to a whole character.
  defp truncate(repr) do
    if byte_size(repr) > 50 do
      chars = String.codepoints(repr)
      head = take_bytes(chars, 25)
      tail = chars |> Enum.reverse() |> take_bytes(24) |> Enum.reverse()
      Enum.join(head) <> "..." <> Enum.join(tail)
    else
      repr
    end
  end

  defp take_bytes(chars, limit) do
    chars
    |> Enum.reduce_while({[], 0}, fn char, {kept, size} ->
      size = size + byte_size(char)
      if size > limit, do: {:halt, {kept, size}}, else: {:cont, {[char | kept], size}}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp type_name(value) when is_binary(value), do: "str"
  defp type_name(value) when is_boolean(value), do: "bool"
  defp type_name(nil), do: "NoneType"
  defp type_name(value) when is_integer(value), do: "int"
  defp type_name(value) when is_float(value) or value in [:nan, :inf, :neg_inf], do: "float"
  defp type_name(value) when is_list(value), do: "list"
  defp type_name(%PyJSON.Object{}), do: "dict"

  @errno %{
    eperm: {1, "Operation not permitted"},
    enoent: {2, "No such file or directory"},
    eio: {5, "Input/output error"},
    eacces: {13, "Permission denied"},
    eexist: {17, "File exists"},
    exdev: {18, "Invalid cross-device link"},
    enotdir: {20, "Not a directory"},
    eisdir: {21, "Is a directory"},
    enospc: {28, "No space left on device"},
    erofs: {30, "Read-only file system"},
    enametoolong: {36, "File name too long"},
    enotempty: {39, "Directory not empty"},
    edquot: {122, "Disk quota exceeded"}
  }

  @doc """
  `str(OSError)` on Linux: `[Errno N] strerror: <names>`, where `names` is
  the path's `repr` (or `repr(src) -> repr(dst)`). A reason with no errno here reads
  as Erlang names it.
  """
  def os_error(reason, names) do
    case Map.fetch(@errno, reason) do
      {:ok, {n, text}} -> "[Errno #{n}] #{text}: #{names}"
      :error -> "#{:file.format_error(reason)}: #{names}"
    end
  end
end
