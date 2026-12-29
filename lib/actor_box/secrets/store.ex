defmodule ActorBox.Secrets.Store do
  @moduledoc """
  `secrets.json` as the Python server's `FileSecretsStore` reads and writes it
  (`openhands/agent_server/persistence/store.py`): a map of named custom
  secrets (`Secrets`, `CustomSecret`), each value a Fernet token under the
  server's cipher, or plaintext without one.

  - Loading never fails loudly: a file that is missing, unparsable, of the
    wrong shape, or with a name `CustomSecret` refuses reads as no secrets
    (`nil`); a value no key decrypts reads as unset, or, strictly (the
    read-modify-write paths), makes the whole load `nil`. Only a file that
    cannot be read at all is an error (`{:error, posix}`), as Python
    re-raises an `OSError`.
  - Writes refuse to replace a file that exists but does not load
    (`{:error, :refused}`, Python's `RuntimeError`), and keep the file's
    `_credential_versions`, giving a fresh version to a versioned secret
    whose value changes.
  - The directory, lock file (`.secrets.lock`), atomic owner-only write and
    `indent=2` JSON are `ActorBox.Settings.Store`'s, which match Python's.
  """

  require Logger

  alias ActorBox.Cipher
  alias ActorBox.Secrets.Egress
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.{Model, Store}

  defstruct [:dir, :cipher]

  @type t :: %__MODULE__{dir: Path.t(), cipher: Cipher.t() | nil}

  @name ~r/\A[a-zA-Z][a-zA-Z0-9_]{0,63}\z/

  @doc "The store in `dir` (the settings store's directory)."
  def new(dir, cipher \\ nil), do: %__MODULE__{dir: dir, cipher: cipher}

  def path(%__MODULE__{dir: dir}), do: Path.join(dir, "secrets.json")
  defp lock_path(%__MODULE__{dir: dir}), do: Path.join(dir, ".secrets.lock")

  @doc "Whether `name` is a valid secret name (`SECRET_NAME_PATTERN`)."
  def valid_name?(name), do: is_binary(name) and Regex.match?(@name, name)

  @doc """
  `FileSecretsStore.load(strict=...)`: `{:ok, secrets}` with `secrets` the
  `[{name, %{secret: value | nil, description: text | nil}}]` in file order,
  `{:ok, nil}` when there is nothing loadable, `{:error, posix}`.
  """
  def load(store, opts \\ []) do
    case File.read(path(store)) do
      {:ok, bytes} ->
        {:ok, parse(store, bytes, Keyword.get(opts, :strict, false))}

      {:error, :enoent} ->
        {:ok, nil}

      {:error, reason} ->
        Logger.error("Cannot access secrets file: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp parse(store, bytes, strict) do
    context = if store.cipher, do: %{cipher: store.cipher, strict: strict}, else: %{}

    with {:ok, data} <- Store.decode(bytes),
         {:ok, model} <- Model.validate("Secrets", normalize(data), context),
         secrets = model |> Model.get("custom_secrets") |> Map.fetch!(:pairs),
         true <- Enum.all?(secrets, fn {_, secret} -> valid_name?(Model.get(secret, "name")) end) do
      Enum.map(secrets, fn {key, secret} ->
        {key,
         %{secret: Model.get(secret, "secret"), description: Model.get(secret, "description")}}
      end)
    else
      {:error, {:decryption, _}} ->
        Logger.error("Cannot load secrets for update: a value cannot be decrypted")
        nil

      _ ->
        Logger.error("Failed to load secrets")
        nil
    end
  end

  # Secrets._normalize_inputs: each entry named by its key; a string is the
  # value itself; anything else is dropped.
  defp normalize(%Object{} = data) do
    case Object.get(data, "custom_secrets") do
      %Object{pairs: pairs} ->
        converted =
          Enum.flat_map(pairs, fn
            {name, %Object{} = value} ->
              [
                {name,
                 %Object{
                   pairs: [
                     {"name", name},
                     {"secret", Object.get(value, "secret")},
                     {"description", Object.get(value, "description")}
                   ]
                 }}
              ]

            {name, value} when is_binary(value) ->
              [
                {name, %Object{pairs: [{"name", name}, {"secret", value}, {"description", nil}]}}
              ]

            _ ->
              []
          end)

        Object.put(data, "custom_secrets", %Object{pairs: converted})

      _ ->
        data
    end
  end

  defp normalize(data), do: data

  @doc """
  `get_secret`: the value, or nil when there is none. Only a direct value
  leaves the store this way: a gate reference is refused
  (`{:error, {:gate, message}}`).
  """
  def get_secret(store, name) do
    case get_for_local_resolution(store, name) do
      {:ok, value} ->
        if Egress.protected?(value),
          do: Egress.error("Protected credentials require a supported gate route."),
          else: {:ok, value}

      error ->
        error
    end
  end

  @doc """
  `get_for_local_resolution`: the stored value or gate reference, or nil.
  A gate slot whose state cannot be read is refused rather than missing.
  """
  def get_for_local_resolution(store, name) do
    locked(store, fn ->
      case load(store) do
        {:ok, nil} ->
          if Egress.supports_slot?(name) and File.exists?(path(store)),
            do: Egress.error("Cannot read credential gate state."),
            else: {:ok, nil}

        {:ok, secrets} ->
          case List.keyfind(secrets, name, 0) do
            {_, %{secret: nil}} ->
              if Egress.supports_slot?(name),
                do: Egress.error("Cannot read credential gate state."),
                else: {:ok, nil}

            {_, %{secret: value}} ->
              {:ok, value}

            nil ->
              {:ok, nil}
          end

        error ->
          error
      end
    end)
  end

  @doc """
  `load_for_listing`: `load/1`, but a server opted in to the gate must tell
  missing from unreadable state, so an unreadable file is refused there
  (`{:error, {:gate, message}}`).
  """
  def load_for_listing(store) do
    if Egress.opted_in?() do
      locked(store, fn ->
        case load(store, strict: true) do
          {:ok, nil} ->
            if File.exists?(path(store)),
              do: Egress.error("Cannot read credential gate state."),
              else: {:ok, nil}

          other ->
            other
        end
      end)
    else
      load(store)
    end
  end

  @doc """
  `set_secret` (an upsert). `:ok`, `{:error, :refused}`, `{:error, posix}`
  or `{:error, {:gate, message}}`: the keep value (`gate:v1:keep`) keeps
  a protected entry's reference, and a reference replaces or is replaced
  only by a reference to the same slot.
  """
  def set_secret(store, name, value, description) do
    locked(store, fn ->
      with {:ok, secrets} <- load_for_update(store),
           previous = previous_value(secrets, name),
           {:ok, value} <- kept(value, previous, name),
           :ok <- check_replacement(name, previous, value) do
        entry = %{secret: value, description: description}

        secrets =
          if List.keymember?(secrets, name, 0),
            do: List.keyreplace(secrets, name, 0, {name, entry}),
            else: secrets ++ [{name, entry}]

        versions = load_versions(store)

        versions =
          if List.keymember?(versions, name, 0),
            do: List.keyreplace(versions, name, 0, {name, fresh_version()}),
            else: versions

        save(store, secrets, versions)
      end
    end)
  end

  @doc "`delete_secret`: `{:ok, existed?}`, `{:error, :refused}` or `{:error, posix}`."
  def delete_secret(store, name) do
    locked(store, fn ->
      case load(store, strict: true) do
        {:ok, nil} ->
          if File.exists?(path(store)), do: {:error, :refused}, else: {:ok, false}

        {:ok, secrets} ->
          if List.keymember?(secrets, name, 0) do
            versions = store |> load_versions() |> List.keydelete(name, 0)

            with :ok <- save(store, List.keydelete(secrets, name, 0), versions),
                 do: {:ok, true}
          else
            {:ok, false}
          end

        error ->
          error
      end
    end)
  end

  defp previous_value(secrets, name) do
    case List.keyfind(secrets, name, 0) do
      {_, %{secret: value}} -> value
      nil -> nil
    end
  end

  # A description-only PUT never sends the reference back to the client or
  # overwrites a concurrent rotation.
  defp kept(value, previous, name) do
    cond do
      value != Egress.keep() ->
        {:ok, value}

      previous in [nil, ""] ->
        Egress.error("Missing gate registration.")

      true ->
        with :ok <- Egress.check_reference(previous, name), do: {:ok, previous}
    end
  end

  # _check_replacement.
  defp check_replacement(name, previous, value) do
    if Egress.protected?(previous) or Egress.protected?(value),
      do: Egress.check_reference(value, name),
      else: :ok
  end

  defp load_for_update(store) do
    case load(store, strict: true) do
      {:ok, nil} -> if File.exists?(path(store)), do: {:error, :refused}, else: {:ok, []}
      other -> other
    end
  end

  # _save_with_versions.
  defp save(store, secrets, versions) do
    mode =
      if store.cipher do
        {:encrypted, store.cipher}
      else
        if Enum.any?(secrets, fn {_, %{secret: s}} -> s not in [nil, ""] end) do
          Logger.warning(
            "Saving secrets in PLAINTEXT (no cipher configured). " <>
              "Configure OH_SECRET_KEY for production deployments."
          )
        end

        :plaintext
      end

    custom =
      Enum.map(secrets, fn {name, %{secret: secret, description: description}} ->
        model = %Model{
          name: "CustomSecret",
          fields: [{"name", name}, {"secret", secret}, {"description", description}]
        }

        {name, Model.dump(model, mode)}
      end)

    data = %Object{pairs: [{"custom_secrets", %Object{pairs: custom}}]}

    data =
      if versions == [],
        do: data,
        else: Object.put(data, "_credential_versions", %Object{pairs: versions})

    with :ok <- Store.ensure_secure_directory(store.dir) do
      Store.atomic_write(path(store), ActorBox.PyJSON.encode_indented!(data))
    end
  end

  # _load_versions: name -> non-empty version string, from the file as it is.
  defp load_versions(store) do
    with {:ok, bytes} <- File.read(path(store)),
         {:ok, %Object{} = data} <- Store.decode(bytes),
         %Object{pairs: pairs} <- Object.get(data, "_credential_versions") do
      Enum.filter(pairs, fn {_, v} -> is_binary(v) and v != "" end)
    else
      _ -> []
    end
  end

  # secrets.token_urlsafe(24).
  defp fresh_version, do: Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

  defp locked(store, fun), do: Store.with_file_lock(store.dir, lock_path(store), fun)
end
