defmodule ActorBox.Projects.Channels do
  @moduledoc """
  The instance's channels: the Python server's `ChannelStore`
  (`project_channels.py`). A channel is only a name that groups artifacts
  across projects; the names are kept in `<persistence_dir>/channels.json`
  (`{"channels": [...]}`, as typed), under `.channels.lock`. Each artifact
  names at most one channel in its own record.
  """

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Projects.Store

  @name ~r/\A[A-Za-z0-9](?:[A-Za-z0-9 _-]{0,46}[A-Za-z0-9_-])?\z/

  def max_name, do: 48

  defp path, do: Path.join(Store.default_dir(), "channels.json")

  @doc "`valid_channel_name`."
  def valid_name?(name), do: is_binary(name) and Regex.match?(@name, name)

  @doc "Every channel name, as typed, sorted ignoring case (a stable sort)."
  def list, do: Enum.sort_by(read(), &fold/1)

  @doc "The channel `name` names, ignoring case and surrounding space, as typed."
  def find(name) do
    folded = name |> py_strip() |> fold()
    Enum.find(read(), &(fold(&1) == folded))
  end

  @doc "Adds a channel: `{:ok, name}` or `:exists`."
  def create(name) do
    locked(fn ->
      channels = read()

      if Enum.any?(channels, &(fold(&1) == fold(name))) do
        :exists
      else
        write(channels ++ [name])
        {:ok, name}
      end
    end)
  end

  @doc "Removes a channel; the name removed, or nil."
  def delete(name) do
    locked(fn ->
      channels = read()
      found = Enum.find(channels, &(fold(&1) == fold(name)))
      if found != nil, do: write(Enum.reject(channels, &(&1 == found)))
      found
    end)
  end

  @doc "`str.casefold`, close enough for channel names (letters, digits, ` _-`)."
  def fold(name), do: String.downcase(name, :default)

  # str.strip(): Unicode whitespace at both ends.
  defp py_strip(text), do: String.trim(text)

  defp locked(fun) do
    lock = Path.join(Path.dirname(path()), ".channels.lock")

    case ActorBox.Settings.Store.with_file_lock(Path.dirname(lock), lock, fun) do
      {:error, reason} when is_atom(reason) -> raise File.Error, reason: reason, path: lock
      result -> result
    end
  end

  defp read do
    case File.read(path()) do
      {:ok, raw} ->
        case PyJSON.decode(raw) do
          {:ok, %Object{} = data} ->
            case Object.get(data, "channels", []) do
              list when is_list(list) ->
                if Enum.all?(list, &is_binary/1),
                  do: list,
                  else: raise(ActorBox.Unhandled, "channels.json is not valid")

              _ ->
                raise ActorBox.Unhandled, "channels.json is not valid"
            end

          _ ->
            raise ActorBox.Unhandled, "channels.json is not valid JSON"
        end

      {:error, :enoent} ->
        []

      {:error, reason} ->
        raise File.Error, reason: reason, action: "read file", path: path()
    end
  end

  defp write(channels) do
    File.mkdir_p!(Path.dirname(path()))

    tmp =
      Path.join(
        Path.dirname(path()),
        ".channels.#{binary_part(ActorBox.Wire.uuid_hex(), 0, 8)}.tmp"
      )

    try do
      File.write!(tmp, PyJSON.encode_pydantic!(PyJSON.object(channels: channels)))
      File.rename!(tmp, path())
    after
      File.rm(tmp)
    end

    true
  end
end
