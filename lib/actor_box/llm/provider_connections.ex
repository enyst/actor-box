defmodule ActorBox.LLM.ProviderConnections do
  @moduledoc """
  The SDK's `ProviderConnectionStore`
  (`openhands/sdk/llm/provider_connection_store.py`): shared LLM credentials
  (an `api_key` and an optional `base_url`) that LLM profiles reference by
  id, all in `<profile dir>/provider-connections/provider_connections.json`
  (`json.dumps(indent=2)`, written through a 0600 temporary file), under the
  store's lock (`.provider-connections.lock`).

  With a cipher each key is encrypted at rest; a key no configured key can
  decrypt fails the whole read (`SecretField(undecryptable="raise")`), so a
  read-modify-write never destroys it. Every unreadable state is
  `{:error, {:invalid, message}}` with Python's message (`Invalid`, a 400).

  Connections are `%ActorBox.Settings.Model{name: "ProviderConnection"}`,
  keys held in plaintext.
  """

  alias ActorBox.{FileLock, PyErrors, PyJSON}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Secrets.Egress
  alias ActorBox.Settings.Model

  @filename "provider_connections.json"
  @schema_version 1
  @max 64
  @id ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z/

  @doc "The store's directory under the profile directory (created, as the constructor does)."
  def dir(profile_dir) do
    dir = Path.join(profile_dir, "provider-connections")
    File.mkdir_p(dir)
    dir
  end

  defp path(dir), do: Path.join(dir, @filename)

  defp locked(dir, fun),
    do:
      FileLock.with_lock(Path.join(dir, ".provider-connections.lock"), fun,
        busy: "Profile store is busy. Please retry.",
        log: "[Provider Connections] Failed to acquire lock within"
      )

  @doc "`list(cipher=...)`: `{:ok, [connection]}` in stored order."
  def list(dir, cipher) do
    locked(dir, fn ->
      with {:ok, persisted} <- read(dir, cipher), do: {:ok, Model.get(persisted, "connections")}
    end)
  end

  @doc "`get(id, cipher=...)`: `{:ok, connection | nil}`."
  def get(dir, id, cipher) do
    locked(dir, fn ->
      with {:ok, persisted} <- read(dir, cipher) do
        {:ok, Enum.find(Model.get(persisted, "connections"), &(Model.get(&1, "id") == id))}
      end
    end)
  end

  @doc "`create(connection, cipher=...)`: `:ok`, `{:error, :limit}` or `{:error, {:invalid, msg}}`."
  def create(dir, connection, cipher) do
    id = Model.get(connection, "id")

    if Regex.match?(@id, id) do
      locked(dir, fn ->
        with {:ok, persisted} <- read(dir, cipher) do
          connections = Model.get(persisted, "connections")

          cond do
            Enum.any?(connections, &(Model.get(&1, "id") == id)) ->
              {:error, {:invalid, "Provider connection #{inspect_py(id)} already exists"}}

            length(connections) >= @max ->
              {:error, :limit}

            true ->
              with :ok <- check_gate(connection),
                   do:
                     write(
                       dir,
                       Model.put(persisted, "connections", connections ++ [connection]),
                       cipher
                     )
          end
        end
      end)
    else
      {:error, {:invalid, "Invalid provider connection id: #{inspect_py(id)}"}}
    end
  end

  @doc "`update(connection, cipher=...)`: `:ok`, `{:error, :not_found}` or `{:error, {:invalid, msg}}`."
  def update(dir, connection, cipher) do
    id = Model.get(connection, "id")

    locked(dir, fn ->
      with {:ok, persisted} <- read(dir, cipher) do
        connections = Model.get(persisted, "connections")

        if Enum.any?(connections, &(Model.get(&1, "id") == id)) do
          updated =
            Enum.map(connections, &if(Model.get(&1, "id") == id, do: connection, else: &1))

          with :ok <- check_gate(connection),
               do: write(dir, Model.put(persisted, "connections", updated), cipher)
        else
          {:error, :not_found}
        end
      end
    end)
  end

  @doc "`delete(id, cipher=...)`: `:ok`, `{:error, :not_found}` or `{:error, {:invalid, msg}}`."
  def delete(dir, id, cipher) do
    locked(dir, fn ->
      with {:ok, persisted} <- read(dir, cipher) do
        connections = Model.get(persisted, "connections")
        remaining = Enum.reject(connections, &(Model.get(&1, "id") == id))

        if length(remaining) == length(connections),
          do: {:error, :not_found},
          else: write(dir, Model.put(persisted, "connections", remaining), cipher)
      end
    end)
  end

  # _check_gate: a protected key (a gate reference) only in a connection
  # with the reserved id prefix, and such a connection only for OpenAI's
  # own endpoint with a reference to the OPENAI_API_KEY slot.
  defp check_gate(connection) do
    key = api_key_value(connection)
    reserved = String.starts_with?(Model.get(connection, "id"), Egress.connection_prefix())

    if reserved or Egress.protected?(key) do
      with :ok <- Egress.check_reference(key, "OPENAI_API_KEY") do
        if not reserved or Model.get(connection, "provider") != "openai" or
             Model.get(connection, "base_url") not in [nil, ""],
           do: Egress.error("Create a dedicated OpenAI gate connection without a custom URL."),
           else: :ok
      end
    else
      :ok
    end
  end

  @doc "`ProviderConnection.api_key_value()`: the key, or nil when unset or blank."
  def api_key_value(connection) do
    case Model.get(connection, "api_key") do
      key when is_binary(key) -> if ActorBox.Settings.Validators.blank?(key), do: nil, else: key
      _ -> nil
    end
  end

  @doc "A new connection, as the create route builds it."
  def new(fields) do
    {:ok, connection} = Model.validate("ProviderConnection", PyJSON.object(fields))
    connection
  end

  # _read: a missing file is an empty store; anything unreadable is Invalid.
  defp read(dir, cipher) do
    case File.read(path(dir)) do
      {:error, :enoent} ->
        {:ok, empty()}

      {:error, reason} ->
        {:error,
         {:invalid, "Provider connections file is unreadable: #{os_error(reason, path(dir))}"}}

      {:ok, bytes} ->
        with {:ok, raw} <- loads(bytes),
             {:ok, raw} <- check_version(raw) do
          context = if cipher, do: %{cipher: cipher}, else: %{}

          case Model.validate("PersistedProviderConnections", raw, context) do
            {:ok, persisted} ->
              {:ok, persisted}

            {:error, {:validation, errors}} ->
              {:error,
               {:invalid, PyErrors.validation_error("PersistedProviderConnections", errors)}}

            {:error, {:exception, _type, message}} ->
              {:error, {:invalid, message}}
          end
        end
    end
  end

  defp loads(bytes) do
    case PyErrors.json_loads(bytes) do
      {:ok, %Object{} = raw} ->
        {:ok, raw}

      {:ok, _} ->
        {:error, {:invalid, "Provider connections file must contain a JSON object"}}

      {:error, :encoding} ->
        {:error, {:invalid, "Provider connections file is not UTF-8"}}

      {:error, message} ->
        {:error, {:invalid, "Provider connections file is unreadable: #{message}"}}
    end
  end

  # isinstance(version, int) holds for booleans too.
  defp check_version(raw) do
    version =
      case Object.get(raw, "schema_version", @schema_version) do
        true -> 1
        false -> 0
        v -> v
      end

    cond do
      not is_integer(version) ->
        {:error, {:invalid, "schema_version must be an integer"}}

      version > @schema_version ->
        {:error,
         {:invalid, "schema_version #{version} is newer than supported #{@schema_version}"}}

      true ->
        {:ok, Object.put(raw, "schema_version", @schema_version)}
    end
  end

  defp empty do
    {:ok, persisted} = Model.validate("PersistedProviderConnections", %Object{})
    persisted
  end

  # _write: cipher_context with a cipher, plaintext without.
  defp write(dir, persisted, cipher) do
    mode = if cipher, do: {:encrypted, cipher}, else: :plaintext
    bytes = persisted |> Model.dump(mode) |> PyJSON.encode_indented!()

    case FileLock.atomic_write(path(dir), bytes) do
      :ok -> :ok
      {:error, reason} -> {:error, {:os, os_error(reason, path(dir))}}
    end
  end

  defp inspect_py(value), do: ActorBox.Settings.Validators.py_repr(value)

  defp os_error(reason, path), do: "#{:file.format_error(reason)}: '#{path}'"
end
