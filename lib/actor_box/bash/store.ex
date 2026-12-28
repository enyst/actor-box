defmodule ActorBox.Bash.Store do
  @moduledoc """
  The bash events directory as `BashEventService` keeps it: one file per
  event, named `<YYYYMMDDHHMMSSffffff>_<kind>[_<command_id>]_<event_id>`
  (UTC, so names sort by time), holding `json.dumps(event, indent=2)`,
  encrypted with the server's cipher when it has one. A Fernet file is
  decrypted with the current key, then the previous ones; a plaintext file
  from before encryption still reads; a file that does not read is
  skipped.

  Events are `PyJSON.Object`s in the models' field order (`BashCommand`,
  `BashOutput`, `BashError`), ids as 32 hex digits.
  """

  require Logger

  alias ActorBox.{Cipher, PyJSON}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model

  @fernet_prefix "gAAAAA"

  ## Events

  @doc "A new `BashCommand` (`ExecuteBashRequest` with its `cwd` settled)."
  def command(command, cwd, timeout),
    do:
      PyJSON.object(
        command: command,
        cwd: cwd,
        timeout: timeout,
        id: uuid(),
        timestamp: now(),
        kind: "BashCommand"
      )

  @doc "A new `BashOutput` of `command_id`."
  def output(command_id, order, fields \\ []),
    do:
      PyJSON.object(
        id: uuid(),
        timestamp: now(),
        command_id: command_id,
        order: order,
        exit_code: Keyword.get(fields, :exit_code),
        stdout: Keyword.get(fields, :stdout),
        stderr: Keyword.get(fields, :stderr),
        kind: "BashOutput"
      )

  @doc "A `BashError` (what the bash socket answers a refused frame with)."
  def error(code, detail),
    do: PyJSON.object(id: uuid(), timestamp: now(), code: code, detail: detail, kind: "BashError")

  defp uuid, do: ActorBox.Wire.uuid_hex()

  # utc_now() as pydantic writes it: microseconds only when there are any.
  defp now do
    utc = DateTime.utc_now()

    case utc.microsecond do
      {0, _} -> utc |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      _ -> DateTime.to_iso8601(utc)
    end
  end

  ## Files

  @doc "`_save_event_to_file`."
  def save(dir, %Object{} = event, cipher) do
    File.mkdir_p!(dir)
    data = PyJSON.encode_indented!(event)
    data = if cipher, do: Cipher.encrypt(cipher, data), else: data
    File.write!(Path.join(dir, filename(event)), data)
  end

  @doc "`_get_event_filename`."
  def filename(%Object{} = event) do
    parts = [timestamp_name(Object.get(event, "timestamp")), Object.get(event, "kind")]
    parts = if c = Object.get(event, "command_id"), do: parts ++ [c], else: parts
    Enum.join(parts ++ [Object.get(event, "id")], "_")
  end

  @doc """
  `_timestamp_to_str`: a datetime's JSON text as a file-name prefix, in
  UTC (a naive time taken as UTC).
  """
  def timestamp_name(text) do
    utc =
      case DateTime.from_iso8601(text) do
        {:ok, dt, _offset} ->
          DateTime.to_naive(dt)

        {:error, _} ->
          NaiveDateTime.from_iso8601!(text)
      end

    {micro, _} = utc.microsecond

    Calendar.strftime(utc, "%Y%m%d%H%M%S") <>
      String.pad_leading(Integer.to_string(micro), 6, "0")
  end

  @doc "`_load_event_from_file`: the event, or nil (logged)."
  def load(path, cipher) do
    with {:ok, data} <- File.read(path),
         {:ok, json} <- plaintext(path, data, cipher),
         {:ok, %Object{} = raw} <- PyJSON.decode(json),
         {:ok, event} <- validate(raw) do
      event
    else
      {:error, :logged} ->
        nil

      other ->
        Logger.error("Error loading event from #{path}: #{inspect(other)}")
        nil
    end
  end

  defp plaintext(path, @fernet_prefix <> _ = data, cipher) do
    cond do
      cipher == nil ->
        Logger.error("Event file #{path} is encrypted but no cipher is configured")
        {:error, :logged}

      true ->
        case Cipher.decrypt(cipher, String.trim(data)) do
          {:ok, json} when is_binary(json) ->
            {:ok, json}

          _ ->
            Logger.error("Event file #{path} does not decrypt with any key")
            {:error, :logged}
        end
    end
  end

  defp plaintext(_path, data, _cipher), do: {:ok, data}

  # BashEventBase.model_validate_json: the kind picks the model; ids are
  # read as UUIDs and written as hex; defaults filled; extra keys ignored.
  defp validate(raw) do
    case Object.get(raw, "kind") do
      "BashCommand" ->
        with {:ok, command} <- str(raw, "command", :required),
             {:ok, cwd} <- str(raw, "cwd", nil),
             {:ok, timeout} <- int(raw, "timeout", 300),
             {:ok, id, timestamp} <- base(raw) do
          {:ok,
           PyJSON.object(
             command: command,
             cwd: cwd,
             timeout: timeout,
             id: id,
             timestamp: timestamp,
             kind: "BashCommand"
           )}
        end

      "BashOutput" ->
        with {:ok, id, timestamp} <- base(raw),
             {:ok, command_id} <- id(raw, "command_id", :required),
             {:ok, order} <- int(raw, "order", 0),
             {:ok, exit_code} <- int(raw, "exit_code", nil),
             {:ok, stdout} <- str(raw, "stdout", nil),
             {:ok, stderr} <- str(raw, "stderr", nil) do
          {:ok,
           PyJSON.object(
             id: id,
             timestamp: timestamp,
             command_id: command_id,
             order: order,
             exit_code: exit_code,
             stdout: stdout,
             stderr: stderr,
             kind: "BashOutput"
           )}
        end

      "BashError" ->
        with {:ok, id, timestamp} <- base(raw),
             {:ok, code} <- str(raw, "code", :required),
             {:ok, detail} <- str(raw, "detail", :required) do
          {:ok,
           PyJSON.object(
             id: id,
             timestamp: timestamp,
             code: code,
             detail: detail,
             kind: "BashError"
           )}
        end

      other ->
        {:error, {:kind, other}}
    end
  end

  defp base(raw) do
    with {:ok, id} <- id(raw, "id", :generate),
         {:ok, timestamp} <- timestamp(raw) do
      {:ok, id, timestamp}
    end
  end

  defp id(raw, key, default) do
    case Object.fetch(raw, key) do
      :error when default == :generate ->
        {:ok, uuid()}

      :error ->
        {:error, {:missing, key}}

      {:ok, value} when is_binary(value) ->
        with {:error, _} <- Model.parse_uuid(value), do: {:error, {:uuid, key}}

      {:ok, _} ->
        {:error, {:uuid, key}}
    end
  end

  defp timestamp(raw) do
    case Object.fetch(raw, "timestamp") do
      :error ->
        {:ok, now()}

      {:ok, value} ->
        case ActorBox.PyDatetime.parse(value) do
          {:ok, text} -> {:ok, text}
          _ -> {:error, :timestamp}
        end
    end
  end

  defp str(raw, key, default) do
    case Object.fetch(raw, key) do
      :error when default == :required -> {:error, {:missing, key}}
      :error -> {:ok, default}
      {:ok, nil} when default != :required -> {:ok, nil}
      {:ok, value} when is_binary(value) -> {:ok, value}
      _ -> {:error, {:type, key}}
    end
  end

  defp int(raw, key, default) do
    case Object.fetch(raw, key) do
      :error -> {:ok, default}
      {:ok, nil} when default == nil -> {:ok, nil}
      {:ok, value} when is_integer(value) -> {:ok, value}
      {:ok, value} when is_float(value) and value == trunc(value) -> {:ok, trunc(value)}
      _ -> {:error, {:type, key}}
    end
  end

  ## Reads

  @doc "`_get_bash_event_sync`: the first file (directory order) named `..._<id>`."
  def get(dir, event_id, cipher) do
    File.mkdir_p!(dir)
    suffix = "_" <> event_id

    dir
    |> list()
    |> Enum.find(&String.ends_with?(&1, suffix))
    |> case do
      nil -> nil
      name -> load(Path.join(dir, name), cipher)
    end
  end

  # os.scandir's order (readdir), names as Python decodes them.
  defp list(dir) do
    case :file.list_dir_all(String.to_charlist(dir)) do
      {:ok, names} -> Enum.map(names, &IO.chardata_to_string/1)
      {:error, _} -> []
    end
  end

  @doc """
  `_search_bash_events_sync`: `filters` has `kind`, `command_id` (hex),
  `gte` and `lt` (file-name prefixes) and `order_gt`; `{items, next_page_id}`.
  """
  def search(dir, filters, sort_desc, page_id, limit, cipher) do
    File.mkdir_p!(dir)

    matched =
      dir
      |> list()
      |> Enum.filter(&matches?(&1, filters))
      |> Enum.sort()
      |> then(&if(sort_desc, do: Enum.reverse(&1), else: &1))

    start = (page_id && Enum.find_index(matched, &(&1 == page_id))) || 0
    page(Enum.drop(matched, start), dir, filters[:order_gt], limit, cipher, [])
  end

  defp matches?(name, filters) do
    parts = String.split(name, "_")

    cond do
      filters[:gte] && name < filters[:gte] ->
        false

      filters[:lt] && name >= filters[:lt] ->
        false

      filters[:kind] && Enum.at(parts, 1) != filters[:kind] ->
        false

      filters[:command_id] && (length(parts) < 4 or Enum.at(parts, 2) != filters[:command_id]) ->
        false

      true ->
        true
    end
  end

  defp page([], _dir, _order_gt, _limit, _cipher, acc), do: {Enum.reverse(acc), nil}

  defp page([name | rest], dir, order_gt, limit, cipher, acc) do
    case load(Path.join(dir, name), cipher) do
      nil ->
        page(rest, dir, order_gt, limit, cipher, acc)

      event ->
        order = Object.get(event, "order")

        cond do
          order_gt != nil and order != nil and order <= order_gt ->
            page(rest, dir, order_gt, limit, cipher, acc)

          length(acc) >= limit ->
            {Enum.reverse(acc), name}

          true ->
            page(rest, dir, order_gt, limit, cipher, [event | acc])
        end
    end
  end

  @doc "`clear_all_events`: the number of files removed."
  def clear(dir) do
    File.mkdir_p!(dir)
    # glob("*"): hidden names are left alone.
    names = dir |> list() |> Enum.reject(&String.starts_with?(&1, ".")) |> Enum.sort()

    for name <- names do
      path = Path.join(dir, name)

      with {:error, reason} <- File.rm(path),
           do: Logger.error("Error deleting event file #{path}: #{inspect(reason)}")
    end

    Logger.info("Cleared #{length(names)} bash events from storage")
    length(names)
  end
end
