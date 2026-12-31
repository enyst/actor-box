defmodule ActorBox.Projects.Memory do
  @moduledoc """
  A project's memory: the Python server's `ProjectMemoryStore`
  (`project_memory.py`). A few short Markdown files in
  `<persistence_dir>/projects/<hex>/memory/`: `MEMORY.md`, the index, and
  topic files of lowercase names. A file's revision is the first 16 hex
  digits of the SHA-256 of its bytes; a write names the revision it was
  based on, and a stale one is refused with the current file.
  """

  alias ActorBox.{PyDatetime, PyJSON}
  alias ActorBox.Projects.Files

  @index "MEMORY.md"
  @max_bytes 64 * 1024
  @topic ~r/\A[a-z0-9](?:[a-z0-9._-]{0,78}[a-z0-9_-])?\.md\z/

  def index, do: @index
  def max_bytes, do: @max_bytes

  @doc "`valid_memory_name`: `MEMORY.md`, or a lowercase topic name (never `memory.md`)."
  def valid_name?(name) when is_binary(name) do
    name == @index or
      (String.downcase(name) != String.downcase(@index) and Regex.match?(@topic, name))
  end

  def valid_name?(_), do: false

  defp memory_dir(hex), do: Path.join(Files.dir(hex), "memory")

  @doc "The index first, then the topic files by name, each without its content."
  def list(hex) do
    directory = memory_dir(hex)

    case File.ls(directory) do
      {:ok, names} ->
        names
        |> Enum.sort()
        |> Enum.filter(&valid_name?/1)
        |> Enum.map(&read(Path.join(directory, &1)))
        |> Enum.reject(&is_nil/1)
        |> Enum.sort_by(&{&1.name != @index, &1.name})

      {:error, _} ->
        []
    end
  end

  @doc "One file with its content, or nil."
  def get(hex, name), do: read(Path.join(memory_dir(hex), name))

  @doc """
  Replaces `name` with `content`. `{:ok, file}`, `{:conflict, current}`
  when the current revision is not `base_revision` (nil for a new file),
  or `:too_large`.
  """
  def write(hex, name, content, base_revision) do
    if byte_size(content) > @max_bytes do
      :too_large
    else
      path = Path.join(memory_dir(hex), name)

      Files.with_lock(hex, fn ->
        current = read(path)

        if revision_of(current) != base_revision do
          {:conflict, current}
        else
          File.mkdir_p!(Path.dirname(path))
          temp = Path.join(Path.dirname(path), ".#{name}.#{ActorBox.Wire.uuid_hex()}.tmp")

          try do
            File.write!(temp, content)
            File.rename!(temp, path)
          after
            File.rm(temp)
          end

          {:ok, read(path)}
        end
      end)
    end
  end

  @doc """
  Deletes `name`: `:ok`, `:not_found`, or `{:conflict, current}` when a
  `base_revision` is given and the file changed since.
  """
  def delete(hex, name, base_revision) do
    path = Path.join(memory_dir(hex), name)

    Files.with_lock(hex, fn ->
      case read(path) do
        nil ->
          :not_found

        current when base_revision != nil and current.revision != base_revision ->
          {:conflict, current}

        _ ->
          # path.unlink(missing_ok=True): any other failure is the route's 500.
          case File.rm(path) do
            :ok ->
              :ok

            {:error, :enoent} ->
              :ok

            {:error, reason} ->
              raise File.Error, reason: reason, action: "remove file", path: path
          end
      end
    end)
  end

  defp revision_of(nil), do: nil
  defp revision_of(file), do: file.revision

  # _read: a regular file that is not a link, decoded with replacement.
  defp read(path) do
    with {:ok, %File.Stat{type: :regular}} <- File.lstat(path),
         {:ok, data} <- File.read(path),
         {:ok, %File.Stat{mtime: mtime}} <- File.stat(path, time: :posix) do
      %{
        name: Path.basename(path),
        size: byte_size(data),
        revision: revision(data),
        updated_at: PyDatetime.from_ns(mtime * 1_000_000_000),
        content: String.replace_invalid(data)
      }
    else
      _ -> nil
    end
  end

  defp revision(data),
    do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower) |> binary_part(0, 16)

  @doc "A `MemoryFile` (no content) as JSON."
  def entry(file),
    do:
      PyJSON.object(
        name: file.name,
        size: file.size,
        revision: file.revision,
        updated_at: file.updated_at
      )

  @doc "A `MemoryFileContent` as JSON."
  def with_content(file),
    do:
      PyJSON.object(
        name: file.name,
        size: file.size,
        revision: file.revision,
        updated_at: file.updated_at,
        content: file.content
      )
end
