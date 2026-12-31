defmodule ActorBox.Projects.Artifacts do
  @moduledoc """
  A project's artifacts: the Python server's `ProjectArtifactStore`
  (`project_artifacts.py`), every earlier version kept.

  The current file sits in `<project files>/artifacts/<name>` with its
  record (`ProjectArtifact`, written as `model_dump_json()`) in
  `artifacts/.meta/<name>.json`. A save that changes the bytes first moves
  the current file and record to `artifacts/.versions/<name>/<n>` and
  `<n>.json`; the new bytes are linked (or copied) to their own numbered
  copy too, so a download never sees a later save's bytes. Checks and swaps
  run under the project's files lock (`ActorBox.Projects.Files`).

  Records are kept as their JSON dumps (`%Object{}`), the conversation id
  as hex.
  """

  alias ActorBox.{PyDatetime, PyJSON}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Projects.Files
  alias ActorBox.Settings.Model

  @max_bytes 100 * 1024 * 1024
  @chunk 1024 * 1024
  @name ~r/\A[A-Za-z0-9](?:[A-Za-z0-9._ ()+-]{0,198}[A-Za-z0-9_()+-])?\z/
  @reserved ~r/\A(con|prn|aux|nul|com[0-9]|lpt[0-9])(\..*)?\z/i

  def max_bytes, do: @max_bytes

  @doc "`valid_artifact_name`: a flat name of letters, digits, spaces and `._()+-`."
  def valid_name?(name),
    do: is_binary(name) and Regex.match?(@name, name) and not Regex.match?(@reserved, name)

  defp base(hex), do: Path.join(Files.dir(hex), "artifacts")
  defp meta_dir(hex), do: Path.join(base(hex), ".meta")
  defp meta_path(hex, name), do: Path.join(meta_dir(hex), name <> ".json")
  defp file_path(hex, name), do: Path.join(base(hex), name)
  defp versions_dir(hex, name), do: Path.join([base(hex), ".versions", name])

  @doc "Where the comments on one artifact are kept (`comments_file`)."
  def comments_file(hex, name), do: Path.join([Files.dir(hex), "comments", name <> ".json"])

  @doc "The artifacts whose file exists, newest-updated first."
  def list(hex) do
    case File.ls(meta_dir(hex)) do
      {:ok, entries} ->
        entries
        |> Enum.filter(&String.ends_with?(&1, ".json"))
        |> Enum.map(&read_meta(Path.join(meta_dir(hex), &1)))
        |> Enum.reject(&is_nil/1)
        |> Enum.filter(&regular?(file_path(hex, Object.get(&1, "name"))))
        |> sort_newest()

      {:error, _} ->
        []
    end
  end

  @doc "Records sorted by `updated_at`, newest first (Python's stable reverse sort)."
  def sort_newest(records) do
    records
    |> Enum.with_index()
    |> Enum.sort_by(fn {r, i} -> {-PyDatetime.sort_key(Object.get(r, "updated_at")), i} end)
    |> Enum.map(&elem(&1, 0))
  end

  @doc "`{record, path}` of the current version, or nil."
  def get(hex, name) do
    path = file_path(hex, name)

    case read_meta(meta_path(hex, name)) do
      nil -> nil
      record -> if regular?(path), do: {record, path}, else: nil
    end
  end

  @doc "Every version, newest first; empty when the artifact is gone."
  def versions(hex, name) do
    case get(hex, name) do
      nil ->
        []

      {current, _} ->
        folder = versions_dir(hex, name)

        older =
          case File.ls(folder) do
            {:ok, entries} ->
              entries
              |> Enum.filter(&String.ends_with?(&1, ".json"))
              |> Enum.map(&read_meta(Path.join(folder, &1)))
              |> Enum.reject(&is_nil/1)
              |> Enum.with_index()
              |> Enum.sort_by(fn {r, i} -> {-Object.get(r, "version"), i} end)
              |> Enum.map(&elem(&1, 0))

            {:error, _} ->
              []
          end

        [current | older]
    end
  end

  @doc """
  One version's record and the path of its numbered copy, the current
  version included (a file saved before numbered copies gets one now).
  """
  def get_version(hex, name, version) do
    case get(hex, name) do
      nil ->
        nil

      {current, _} ->
        folder = versions_dir(hex, name)
        path = Path.join(folder, Integer.to_string(version))

        if Object.get(current, "version") == version do
          if regular?(path) do
            {current, path}
          else
            Files.with_lock(hex, fn ->
              case get(hex, name) do
                nil ->
                  nil

                {found, found_path} ->
                  cond do
                    Object.get(found, "version") != version ->
                      :again

                    true ->
                      if not regular?(path) do
                        File.mkdir_p!(folder)
                        link_or_copy(found_path, path)
                      end

                      {found, path}
                  end
              end
            end)
            |> case do
              :again -> get_version(hex, name, version)
              result -> result
            end
          end
        else
          record = read_meta(Path.join(folder, "#{version}.json"))
          if record != nil and regular?(path), do: {record, path}, else: nil
        end
    end
  end

  @doc """
  Stores the bytes at `source` (a file the caller owns) as the next version
  of `name`. Options: `:source` ("user" or "agent"), `:base_version`,
  `:conversation_id` (hex), `:by`, `:by_name`, and `:channel` (absent:
  keep the artifact's channel; a name is checked with `Channels.find`
  under the lock).

  `{:ok, record}`, `{:conflict, current}`, `:too_large`, `{:name_taken,
  other}` or `{:channel_gone, name}`.
  """
  def save(hex, name, source, opts) do
    meta = meta_path(hex, name)
    path = file_path(hex, name)
    File.mkdir_p!(Path.dirname(meta))
    tmp = temp(path)

    try do
      case copy_hashing(source, tmp) do
        :too_large ->
          :too_large

        {:ok, size, sha256} ->
          Files.with_lock(hex, fn -> swap(hex, name, tmp, size, sha256, opts) end)
      end
    after
      File.rm(tmp)
    end
  end

  defp swap(hex, name, tmp, size, sha256, opts) do
    meta = meta_path(hex, name)
    path = file_path(hex, name)
    folded = String.downcase(name)

    taken =
      case File.ls(Path.dirname(meta)) do
        {:ok, entries} ->
          entries
          |> Enum.filter(&String.ends_with?(&1, ".json"))
          |> Enum.map(&String.replace_suffix(&1, ".json", ""))
          |> Enum.find(&(&1 != name and String.downcase(&1) == folded))

        _ ->
          nil
      end

    previous = with {record, _} <- get(hex, name), do: record

    channel = Keyword.fetch(opts, :channel)

    cond do
      taken != nil ->
        {:name_taken, taken}

      previous != nil and sha256(previous, path) == sha256 ->
        case channel do
          :error ->
            {:ok, previous}

          {:ok, wanted} ->
            if wanted == Object.get(previous, "channel") do
              {:ok, previous}
            else
              with {:ok, found} <- existing_channel(wanted) do
                updated = Object.put(previous, "channel", found)
                write_meta(meta, updated)
                {:ok, updated}
              end
            end
        end

      Keyword.get(opts, :base_version) != (previous && Object.get(previous, "version")) ->
        {:conflict, previous}

      true ->
        with {:ok, channel} <- new_channel(channel, previous) do
          versions = versions_dir(hex, name)
          File.mkdir_p!(versions)

          if previous != nil do
            v = Object.get(previous, "version")
            target = Path.join(versions, Integer.to_string(v))
            if not regular?(target), do: File.rename!(path, target)
            write_meta(Path.join(versions, "#{v}.json"), previous)
          end

          new_version = if previous, do: Object.get(previous, "version") + 1, else: 1
          link_or_copy(tmp, Path.join(versions, Integer.to_string(new_version)))
          File.rename!(tmp, path)
          now = ActorBox.Wire.now_iso()

          record =
            PyJSON.object(
              name: name,
              size: size,
              source: Keyword.fetch!(opts, :source),
              conversation_id: Keyword.get(opts, :conversation_id),
              version: new_version,
              by: Keyword.get(opts, :by),
              by_name: Keyword.get(opts, :by_name),
              channel: channel,
              sha256: sha256,
              created_at: if(previous, do: Object.get(previous, "created_at"), else: now),
              updated_at: now
            )

          write_meta(meta, record)
          {:ok, record}
        end
    end
  end

  # The channel a new version is filed in: kept, or an existing one.
  defp new_channel(:error, previous), do: {:ok, previous && Object.get(previous, "channel")}
  defp new_channel({:ok, nil}, _previous), do: {:ok, nil}
  defp new_channel({:ok, name}, _previous), do: existing_channel(name)

  defp existing_channel(nil), do: {:ok, nil}

  defp existing_channel(name) do
    case ActorBox.Projects.Channels.find(name) do
      nil -> {:channel_gone, name}
      found -> {:ok, found}
    end
  end

  @doc """
  Files the artifact in `channel` (nil takes it out of one); not a new
  version. `{:ok, record}`, `:not_found` or `{:channel_gone, name}`.
  """
  def set_channel(hex, name, channel) do
    Files.with_lock(hex, fn ->
      case get(hex, name) do
        nil ->
          :not_found

        {record, _} ->
          with {:ok, channel} <- existing_channel(channel) do
            updated = Object.put(record, "channel", channel)
            write_meta(meta_path(hex, name), updated)
            {:ok, updated}
          end
      end
    end)
  end

  @doc "Takes every artifact of the project out of `channel`."
  def clear_channel(hex, channel) do
    folded = ActorBox.Projects.Channels.fold(channel)

    Files.with_lock(hex, fn ->
      for record <- list(hex),
          c = Object.get(record, "channel"),
          c not in [nil, ""],
          ActorBox.Projects.Channels.fold(c) == folded do
        write_meta(meta_path(hex, Object.get(record, "name")), Object.put(record, "channel", nil))
      end

      :ok
    end)
  end

  @doc "Deletes the artifact with its versions and comments; whether it existed."
  def delete(hex, name) do
    meta = meta_path(hex, name)
    path = file_path(hex, name)

    Files.with_lock(hex, fn ->
      existed = exists?(meta) or exists?(path)
      unlink!(meta)
      unlink!(path)
      File.rm_rf!(versions_dir(hex, name))
      unlink!(comments_file(hex, name))
      existed
    end)
  end

  ## Files

  # Path.exists(): follows links; a dangling link does not exist.
  defp exists?(path), do: File.exists?(path)

  # Path.is_file(): a regular file, links followed.
  defp regular?(path), do: match?({:ok, %File.Stat{type: :regular}}, File.stat(path))

  defp temp(target),
    do:
      Path.join(
        Path.dirname(target),
        ".#{Path.basename(target)}.#{binary_part(ActorBox.Wire.uuid_hex(), 0, 8)}.tmp"
      )

  defp copy_hashing(source, tmp) do
    File.open!(source, [:read, :raw, :binary], fn input ->
      File.open!(tmp, [:write, :raw, :binary], fn out ->
        copy_loop(input, out, 0, :crypto.hash_init(:sha256))
      end)
    end)
  end

  defp copy_loop(input, out, size, hash) do
    case IO.binread(input, @chunk) do
      :eof ->
        {:ok, size, :crypto.hash_final(hash) |> Base.encode16(case: :lower)}

      data when is_binary(data) ->
        size = size + byte_size(data)

        if size > @max_bytes do
          :too_large
        else
          :ok = IO.binwrite(out, data)
          copy_loop(input, out, size, :crypto.hash_update(hash, data))
        end
    end
  end

  # _sha256: the record's digest, else read from the bytes.
  defp sha256(record, path) do
    case Object.get(record, "sha256") do
      digest when is_binary(digest) and digest != "" ->
        digest

      _ ->
        if regular?(path) do
          File.stream!(path, @chunk)
          |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
          |> :crypto.hash_final()
          |> Base.encode16(case: :lower)
        end
    end
  end

  # Path.unlink(missing_ok=True): a file already gone is fine; any other
  # failure is the route's 500, before anything else is removed.
  defp unlink!(path) do
    case File.rm(path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> raise File.Error, reason: reason, action: "remove file", path: path
    end
  end

  defp link_or_copy(source, target) do
    unlink!(target)

    case File.ln(source, target) do
      :ok ->
        :ok

      {:error, _} ->
        partial = temp(target)

        try do
          File.cp!(source, partial)
          File.rename!(partial, target)
        after
          File.rm(partial)
        end
    end
  end

  defp write_meta(meta, record) do
    File.mkdir_p!(Path.dirname(meta))
    tmp = temp(meta)

    try do
      File.write!(tmp, PyJSON.encode_pydantic!(record))
      File.rename!(tmp, meta)
    after
      File.rm(tmp)
    end
  end

  # _read_meta: a record that validates as ProjectArtifact, else nil.
  defp read_meta(meta) do
    with {:ok, raw} <- File.read(meta),
         {:ok, data} <- PyJSON.decode(raw),
         {:ok, model} <- Model.validate("ProjectArtifact", data) do
      dump(model)
    else
      _ -> nil
    end
  end

  @doc "A validated `ProjectArtifact` as its JSON dump, its conversation id as hex."
  def dump(%Model{} = model) do
    %Object{
      pairs:
        for {k, v} <- Model.dump(model, :json).pairs do
          if k == "conversation_id" and is_binary(v),
            do: {k, String.replace(v, "-", "")},
            else: {k, v}
        end
    }
  end
end
