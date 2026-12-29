defmodule ActorBox.Profiles.LLMStore do
  @moduledoc """
  The SDK's `LLMProfileStore` (`openhands/sdk/llm/llm_profile_store.py`) as
  the agent server builds it: one JSON file per named LLM configuration in
  `<profile dir>/profiles/<name>.json`, resolving linked provider
  connections from `<profile dir>/provider-connections`
  (`ActorBox.LLM.ProviderConnections`).

  - Names match `^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$`; `foo.json` addresses
    profile `foo` (`canonical_profile_name`).
  - A profile is `LLM.to_persisted(context)`: the LLM dumped without
    `None`s, `schema_version: 1` last, `json.dumps(indent=2)`, written
    through a 0600 temporary file. Keys are encrypted with a cipher,
    plaintext without, or the placeholder `**********` when secrets are not
    included. A profile linked to a provider connection keeps no inline key
    or `base_url`.
  - Loading is `LLM.load_from_json` then `from_persisted`: a schema-version
    check, `canonicalize_openhands_llm_payload`, validation with the cipher
    (`strict: true` refuses an undecryptable key instead of reading it as
    unset), and the subscription credentials for `auth_type: subscription`.
  - Every operation holds the store's lock (`profiles/.profiles.lock`).

  Errors: `:not_found`, `{:invalid, message}` (Python's `Invalid`, a 400),
  `:decryption` (a 409 naming the profile), `{:provider_missing, message}`
  (`ProviderConnectionNotFound`, a 422), `:limit`, `:exists`,
  `{:deferred, what}` (a subscription login actor-box cannot use yet).
  """

  alias ActorBox.{FileLock, PyErrors, PyJSON}
  alias ActorBox.LLM.{ProviderConnections, Subscription}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.{Migrations, Model, Validators}

  @name ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/
  @redacted "**********"
  @prefix "gAAAAA"
  @schema_version 1

  defstruct [:dir, :connections]

  @doc """
  The store for a profile directory: creates `profiles/` and
  `provider-connections/`, as the constructors do.
  """
  def new(profile_dir) do
    dir = Path.join(profile_dir, "profiles")
    File.mkdir_p(dir)
    %__MODULE__{dir: dir, connections: ProviderConnections.dir(profile_dir)}
  end

  @doc "`canonical_profile_name`: `foo.json` is profile `foo`."
  def canonical(name), do: String.replace_suffix(name, ".json", "")

  @doc "Whether `name` is a valid profile name (`PROFILE_NAME_REGEX`)."
  def valid_name?(name), do: is_binary(name) and Regex.match?(@name, name)

  defp locked(store, fun),
    do:
      FileLock.with_lock(Path.join(store.dir, ".profiles.lock"), fun,
        busy: "Profile store is busy. Please retry.",
        log: "[Profile Store] Failed to acquire lock within"
      )

  defp path(store, name) do
    clean = canonical(name)

    if Regex.match?(@name, clean),
      do: {:ok, Path.join(store.dir, clean <> ".json")},
      else:
        {:error,
         {:invalid,
          "Invalid profile name: #{Validators.py_repr(name)}. Profile names must be 1-64 characters, start with a letter or digit, and contain only letters, digits, '.', '_', or '-'."}}
  end

  defp json_files(store) do
    store.dir
    |> File.ls!()
    |> Enum.filter(&String.ends_with?(&1, ".json"))
    |> Enum.sort()
  end

  ## Listing

  @doc """
  `list_summaries`: `{name, model, base_url, provider_connection_id,
  provider_connection_broken, api_key_set}` per readable profile, in
  file-name order, from the raw JSON. A linked connection is looked up
  without a cipher (only its key's presence counts); an unreadable
  connections file is `{:error, {:invalid, msg}}`.
  """
  def list_summaries(store) do
    locked(store, fn ->
      store
      |> json_files()
      |> Enum.reduce_while({:ok, []}, fn file, {:ok, acc} ->
        name = String.replace_suffix(file, ".json", "")

        with true <- Regex.match?(@name, name),
             {:ok, bytes} <- File.read(Path.join(store.dir, file)),
             {:ok, %Object{} = data} <- PyErrors.json_loads(bytes) do
          case summary(store, name, Migrations.canonicalize_openhands_llm(data)) do
            {:ok, summary} -> {:cont, {:ok, [summary | acc]}}
            error -> {:halt, error}
          end
        else
          _ -> {:cont, {:ok, acc}}
        end
      end)
      |> case do
        {:ok, list} -> {:ok, Enum.reverse(list)}
        error -> error
      end
    end)
  end

  defp summary(store, name, data) do
    api_key = Object.get(data, "api_key")
    key_set = is_binary(api_key) and not Validators.blank?(api_key) and api_key != @redacted
    connection_id = Object.get(data, "provider_connection_id")

    result =
      if is_binary(connection_id) do
        case ProviderConnections.get(store.connections, connection_id, nil) do
          {:ok, nil} -> {:ok, true, key_set}
          {:ok, conn} -> {:ok, false, key_set or ProviderConnections.api_key_value(conn) != nil}
          error -> error
        end
      else
        {:ok, false, key_set}
      end

    with {:ok, broken, key_set} <- result do
      {:ok,
       %{
         name: name,
         model: Object.get(data, "model"),
         base_url: Object.get(data, "base_url"),
         provider_connection_id: connection_id,
         provider_connection_broken: broken,
         api_key_set: key_set
       }}
    end
  end

  ## Loading

  @doc """
  `load(name, cipher=..., resolve_provider=..., strict=...)`: `{:ok, llm}`
  or an error (see the module doc).
  """
  def load(store, name, cipher, opts \\ []) do
    resolve? = Keyword.get(opts, :resolve_provider, true)
    strict = Keyword.get(opts, :strict, false)

    with {:ok, path} <- path(store, name),
         {:ok, llm} <- locked(store, fn -> load_file(path, name, cipher, strict) end) do
      if resolve?, do: resolve(store, llm, cipher, {:profile, name}), else: {:ok, llm}
    end
  end

  defp load_file(path, name, cipher, strict) do
    case File.read(path) do
      {:error, :enoent} ->
        :not_found

      {:error, reason} ->
        failed(name, "[Errno] #{:file.format_error(reason)}: '#{path}'")

      {:ok, bytes} ->
        case PyErrors.json_loads(bytes) do
          {:ok, data} -> from_persisted(data, name, cipher, strict)
          {:error, :encoding} -> failed(name, "'utf-8' codec can't decode the file")
          {:error, message} -> failed(name, message)
        end
    end
    |> case do
      :not_found -> {:error, :not_found}
      other -> other
    end
  end

  defp failed(name, message),
    do: {:error, {:invalid, "Failed to load profile `#{name}`: #{message}"}}

  # LLM.from_persisted.
  defp from_persisted(%Object{} = data, name, cipher, strict) do
    version = Object.get(data, "schema_version", 0)
    version = if Validators.truthy?(version), do: version, else: 0

    cond do
      not is_integer(version) ->
        failed(name, "LLM profile schema_version must be an integer")

      version > @schema_version ->
        failed(
          name,
          "LLM profile schema_version #{version} is newer than supported version #{@schema_version}"
        )

      true ->
        payload =
          data |> Object.delete("schema_version") |> Migrations.canonicalize_openhands_llm()

        with {:ok, llm} <- validate(payload, name, cipher, strict) do
          if Model.get(llm, "auth_type") == "subscription",
            do: subscription(llm, name),
            else: {:ok, llm}
        end
    end
  end

  defp from_persisted(data, name, cipher, strict), do: validate(data, name, cipher, strict)

  defp validate(payload, name, cipher, strict) do
    context = if cipher, do: %{cipher: cipher, strict: strict}, else: %{}

    case Model.validate("LLM", payload, context) do
      {:ok, llm} -> {:ok, llm}
      {:error, {:validation, errors}} -> failed(name, PyErrors.validation_error("LLM", errors))
      {:error, {:exception, _type, message}} -> failed(name, message)
      {:error, {:decryption, _message}} -> {:error, :decryption}
    end
  end

  # Building the runtime LLM of a stored login is not ported, so a
  # subscription profile only ever fails or is deferred here.
  defp subscription(llm, name) do
    case Subscription.runtime_llm(llm) do
      {:error, {:value_error, message}} -> failed(name, message)
      {:error, {:deferred, _}} = deferred -> deferred
    end
  end

  @doc """
  `resolve_provider_connection`: a linked connection's `api_key` and
  `base_url` applied to `llm` (`base_url` as it is, `nil` included). A
  missing connection is an error unless the LLM carries its own key (never
  for a protected `ohgate1-` connection).
  `owner` is `{:profile, name}` or `:config`, for the message.
  """
  def resolve(store, llm, cipher, owner \\ :config) do
    id = Model.get(llm, "provider_connection_id")

    if Validators.truthy?(id) do
      case ProviderConnections.get(store.connections, id, cipher) do
        {:ok, nil} ->
          # A protected connection's profile never falls back to a key of
          # its own.
          if api_key_present?(llm) and
               not String.starts_with?(id, ActorBox.Secrets.Egress.connection_prefix()),
             do: {:ok, llm},
             else: {:error, {:provider_missing, missing_message(owner, id)}}

        {:ok, connection} ->
          llm = Model.put(llm, "base_url", Model.get(connection, "base_url"))

          case ProviderConnections.api_key_value(connection) do
            nil -> {:ok, llm}
            key -> {:ok, Model.put(llm, "api_key", key)}
          end

        error ->
          error
      end
    else
      {:ok, llm}
    end
  end

  defp missing_message(owner, id) do
    who =
      case owner do
        {:profile, name} -> "Profile #{Validators.py_repr(name)}"
        :config -> "LLM config"
      end

    "#{who} references provider connection #{Validators.py_repr(id)}, which does not exist. Update the profile or recreate the connection."
  end

  # _api_key_present: a non-blank key that is not the placeholder.
  defp api_key_present?(llm) do
    case Model.get(llm, "api_key") do
      key when is_binary(key) -> not Validators.blank?(key) and key != @redacted
      _ -> false
    end
  end

  ## Saving

  @doc """
  `save(name, llm, include_secrets=..., cipher=..., max_profiles=...)`.
  `explicit_null_effort` says the request set `reasoning_effort` to null,
  which the LLM's serializer writes back even without `None`s.
  """
  def save(store, name, llm, opts) do
    cipher = Keyword.get(opts, :cipher)
    max = Keyword.get(opts, :max_profiles)

    with {:ok, path} <- path(store, name) do
      locked(store, fn ->
        exists? = File.exists?(path)

        cond do
          max != nil and not exists? and count(store) >= max ->
            {:error, :limit}

          exists? and cipher != nil and undecryptable?(path, cipher) ->
            {:error, :decryption}

          true ->
            llm =
              if Validators.truthy?(Model.get(llm, "provider_connection_id")),
                do: llm |> Model.put("api_key", nil) |> Model.put("base_url", nil),
                else: llm

            mode =
              cond do
                not Keyword.get(opts, :include_secrets, false) -> :redact
                cipher -> {:encrypted, cipher}
                true -> :plaintext
              end

            data = to_persisted(llm, mode, Keyword.get(opts, :explicit_null_effort, false))

            case FileLock.atomic_write(path, PyJSON.encode_indented!(data)) do
              :ok -> :ok
              {:error, reason} -> {:error, {:os, reason}}
            end
        end
      end)
    end
  end

  # Only well-named files count, so stray ones take no slot.
  defp count(store) do
    store
    |> json_files()
    |> Enum.count(&Regex.match?(@name, String.replace_suffix(&1, ".json", "")))
  end

  # _raise_if_undecryptable: any top-level string that is a token no key
  # can decrypt. An unreadable file is left to the save.
  defp undecryptable?(path, cipher) do
    with {:ok, bytes} <- File.read(path),
         {:ok, %Object{pairs: pairs}} <- PyErrors.json_loads(bytes) do
      Enum.any?(pairs, fn {_k, v} ->
        is_binary(v) and String.starts_with?(v, @prefix) and
          ActorBox.Cipher.decrypt(cipher, v) == :error
      end)
    else
      _ -> false
    end
  end

  @doc """
  `LLM.to_persisted(context)`: `model_dump(mode="json", exclude_none=True)`,
  without the key, `base_url` and `extra_headers` of a subscription LLM,
  then `schema_version`.
  """
  def to_persisted(llm, mode, explicit_null_effort \\ false) do
    data = llm |> Model.dump(mode) |> drop_none()

    data =
      if explicit_null_effort and Model.get(llm, "reasoning_effort") == nil,
        do: Object.put(data, "reasoning_effort", nil),
        else: data

    data =
      if Object.get(data, "auth_type") == "subscription",
        do:
          data
          |> Object.delete("api_key")
          |> Object.delete("base_url")
          |> Object.delete("extra_headers"),
        else: data

    Object.put(data, "schema_version", @schema_version)
  end

  # exclude_none: None-valued fields of the model (and of models within)
  # are left out; dict values are kept as they are.
  defp drop_none(%Object{pairs: pairs}),
    do: %Object{pairs: for({k, v} <- pairs, v != nil, do: {k, v})}

  ## Delete and rename

  @doc "`delete(name)`: idempotent."
  def delete(store, name) do
    with {:ok, path} <- path(store, name) do
      locked(store, fn ->
        case File.rm(path) do
          :ok -> :ok
          {:error, :enoent} -> :ok
          {:error, reason} -> {:error, {:os, reason}}
        end
      end)
    end
  end

  @doc "`rename(old, new)`: `:ok`, `{:error, :not_found}` or `{:error, :exists}`."
  def rename(store, old_name, new_name) do
    with {:ok, old_path} <- path(store, old_name),
         {:ok, new_path} <- path(store, new_name) do
      locked(store, fn ->
        cond do
          not File.exists?(old_path) -> {:error, :not_found}
          old_path == new_path -> :ok
          File.exists?(new_path) -> {:error, :exists}
          true -> File.rename(old_path, new_path)
        end
      end)
    end
  end

  @doc """
  `decrypt_incoming_llm_secrets`: a secret posted back as a token the
  cipher can decrypt becomes its plaintext; anything else stays.
  """
  def decrypt_incoming(llm, nil), do: llm

  def decrypt_incoming(llm, cipher) do
    Enum.reduce(
      ~w(api_key aws_access_key_id aws_secret_access_key aws_session_token),
      llm,
      fn field, acc ->
        with value when is_binary(value) <- Model.get(acc, field),
             true <- String.starts_with?(value, @prefix),
             {:ok, plain} <- ActorBox.Cipher.decrypt(cipher, value) do
          Model.put(acc, field, plain)
        else
          _ -> acc
        end
      end
    )
  end
end
