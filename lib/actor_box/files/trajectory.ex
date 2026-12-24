defmodule ActorBox.Files.Trajectory do
  @moduledoc """
  The zip `GET /api/file/download-trajectory/{id}` answers, as the Python
  server's `_create_zip_from_directory` builds it, with the secret
  redaction of `_secret_redaction.py`.

  Entries, in order: the conversation folder itself (`<hex>/`), then every
  path under it sorted as `pathlib` sorts paths (part by part), except the
  top-level `acp` folder and its contents (runtime credentials) and any
  `*.tmp` entry (a save in progress; the children of a `*.tmp` folder are
  still archived). Symlinks are followed; a dangling one is skipped.

  A `*.json` or `*.jsonl` file (suffix in any case) is redacted when its
  bytes are UTF-8 and parse: any string under `api_key`, the AWS key
  fields or `llm_api_key`, and any Fernet token anywhere, becomes
  `**********`, and the document is written back with `json.dumps`'
  defaults. A `.jsonl` file is redacted line by line (`str.splitlines`,
  blank and unparsable lines kept, a redacted line's ending written as
  `\\n` or nothing). A file with nothing to redact is archived as it is.

  The archive is written to a temporary `.<hex>-<random>.zip` in the
  conversations directory, removed once sent; `remove_stale/1` first
  removes such files older than an hour (left by a server that died during
  a download).
  """

  alias ActorBox.{PyErrors, PyJSON}
  alias ActorBox.PyJSON.Object

  @secret_fields ~w(api_key aws_access_key_id aws_secret_access_key aws_session_token llm_api_key)
  @redacted "**********"
  @fernet_prefix "gAAAAA"
  @temp_zip ~r/\A\.[0-9a-f]{32}-\w+\.zip\z/u
  @max_age 60 * 60

  @doc "Remove temporary trajectory zips older than an hour."
  def remove_stale(conversations) do
    cutoff = System.os_time(:second) - @max_age

    case File.ls(conversations) do
      {:ok, names} ->
        for name <- names, Regex.match?(@temp_zip, name) do
          path = Path.join(conversations, name)

          case File.stat(path, time: :posix) do
            {:ok, %File.Stat{mtime: mtime}} when mtime < cutoff -> File.rm(path)
            _ -> :ok
          end
        end

        :ok

      {:error, _} ->
        :ok
    end
  end

  @doc "Write the archive of `dir` into `conversations`; its path."
  def build(dir, conversations, hex) do
    path = Path.join(conversations, ".#{hex}-#{random_suffix()}.zip")
    {:ok, _} = :zip.create(String.to_charlist(path), entries(dir, hex))
    path
  end

  # tempfile's names: eight characters of [a-z0-9_].
  defp random_suffix do
    chars = ~c"abcdefghijklmnopqrstuvwxyz0123456789_"
    for _ <- 1..8, into: "", do: <<Enum.random(chars)>>
  end

  @doc false
  def entries(dir, hex) do
    paths =
      dir
      |> walk("")
      |> Enum.sort_by(&String.split(&1, "/"))
      |> Enum.reject(fn rel ->
        hd(String.split(rel, "/")) == "acp" or suffix(Path.basename(rel)) == ".tmp"
      end)

    [{String.to_charlist(hex <> "/"), <<>>}] ++
      Enum.flat_map(paths, &entry(Path.join(dir, &1), hex <> "/" <> &1))
  end

  # `Path.rglob("*")`: every entry, hidden ones included, without
  # descending into symlinked folders.
  defp walk(dir, rel) do
    case File.ls(dir) do
      {:ok, names} ->
        Enum.flat_map(names, fn name ->
          child_rel = if rel == "", do: name, else: rel <> "/" <> name
          child = Path.join(dir, name)

          case File.lstat(child) do
            {:ok, %File.Stat{type: :directory}} -> [child_rel | walk(child, child_rel)]
            {:ok, _} -> [child_rel]
            {:error, _} -> []
          end
        end)

      {:error, _} ->
        []
    end
  end

  defp entry(path, arcname) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :directory}} ->
        [{String.to_charlist(arcname <> "/"), <<>>}]

      {:ok, %File.Stat{type: :regular}} ->
        case File.read(path) do
          {:ok, data} ->
            data =
              if String.downcase(suffix(Path.basename(path))) in [".json", ".jsonl"],
                do: redacted_json_bytes(data, path) || data,
                else: data

            [{String.to_charlist(arcname), data}]

          {:error, _} ->
            []
        end

      _ ->
        []
    end
  end

  @doc "`PurePath.suffix` for a file name."
  def suffix(name) do
    case :binary.matches(name, ".") do
      [] ->
        ""

      matches ->
        {i, _} = List.last(matches)

        if i > 0 and i < byte_size(name) - 1,
          do: binary_part(name, i, byte_size(name) - i),
          else: ""
    end
  end

  @doc "`redacted_json_bytes(data, path)`: the redacted bytes, or nil."
  def redacted_json_bytes(data, path) do
    cond do
      not String.valid?(data) -> nil
      String.downcase(suffix(Path.basename(path))) == ".jsonl" -> redact_lines(data)
      true -> redact_document(data)
    end
  end

  defp redact_document(text) do
    with {:ok, value} <- PyErrors.json_loads(text),
         {true, value} <- redact(value) do
      PyJSON.encode_spaced!(value)
    else
      _ -> nil
    end
  end

  defp redact_lines(text) do
    {lines, changed} =
      text
      |> splitlines()
      |> Enum.map_reduce(false, fn line, changed ->
        stripped = py_strip(line)

        with false <- stripped == "",
             {:ok, value} <- PyErrors.json_loads(stripped) do
          {now, value} = redact(value)
          newline = if String.ends_with?(line, "\n"), do: "\n", else: ""
          {PyJSON.encode_spaced!(value) <> newline, changed or now}
        else
          _ -> {line, changed}
        end
      end)

    if changed, do: IO.iodata_to_binary(lines)
  end

  # `redact_secrets_in_obj`, on a copy: `{changed?, value}`.
  defp redact(%Object{pairs: pairs}) do
    {pairs, changed} =
      Enum.map_reduce(pairs, false, fn {key, value}, changed ->
        if secret?(key, value) do
          {{key, @redacted}, true}
        else
          {now, value} = redact(value)
          {{key, value}, changed or now}
        end
      end)

    {changed, %Object{pairs: pairs}}
  end

  defp redact(list) when is_list(list) do
    {items, changed} =
      Enum.map_reduce(list, false, fn item, changed ->
        if secret?(nil, item) do
          {@redacted, true}
        else
          {now, item} = redact(item)
          {item, changed or now}
        end
      end)

    {changed, items}
  end

  defp redact(other), do: {false, other}

  defp secret?(key, value) when is_binary(value) and value not in ["", @redacted] do
    String.starts_with?(value, @fernet_prefix) or key in @secret_fields
  end

  defp secret?(_key, _value), do: false

  # `str.splitlines(keepends=True)`: each line with its ending (`\r\n`,
  # or one of the line-break characters).
  @line ~r/[^\n\r\x0b\x0c\x1c\x1d\x1e\x{85}\x{2028}\x{2029}]*(?:\r\n|[\n\r\x0b\x0c\x1c\x1d\x1e\x{85}\x{2028}\x{2029}]|\z)/u
  @doc false
  def splitlines(text) do
    @line |> Regex.scan(text) |> Enum.map(&hd/1) |> Enum.reject(&(&1 == ""))
  end

  # `str.strip()`: Unicode whitespace at both ends.
  defp py_strip(text), do: String.trim(text)
end
