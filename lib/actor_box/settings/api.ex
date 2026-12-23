defmodule ActorBox.Settings.API do
  @moduledoc """
  The Python server's `settings_router.py`: `/api/settings` (GET, sparse
  PATCH), the two form schemas, the MCP server routes under
  `/api/settings/mcp/{settings_key}`, and the secrets routes under
  `/api/settings/secrets`, with the same statuses, bodies (in key order) and
  errors.

  Each handler returns what the router renders:

    * `{:json, status, body}`;
    * `{:text, status, text}` (`text/plain; charset=utf-8`);
    * `{:raw_json, status, bytes}`, JSON recorded from the Python server;
    * `{:server_error, status, detail}`, a 5xx the server raises on purpose
      (`{"detail": "Internal Server Error", "exception": "<status>: <detail>"}`);
    * `{:unhandled, message}`, an exception Python does not catch (a 500
      with an `error_id`).

  Errors follow `openhands.sdk.errors` as the server maps them: `Invalid`
  400, `NotFound` 404, `Conflict` 409, `Unprocessable` 422 (all
  `{"detail": ...}`), `Unavailable` 503 and `OperationFailed` 500 (both hidden
  behind `Internal Server Error`).

  `active_profile` activates a stored LLM profile (`ActorBox.Profiles.LLMStore`)
  as Python does. What is not ported yet: loading an agent or meta profile
  that exists. Python's answers when the profile does not exist (404) are
  reproduced; when one does exist, the route answers 501 until the profile
  stores (F21, F22) are ported. A meta-profile that exists and validates is
  applied.
  """

  require Logger

  alias ActorBox.{Body, Cipher, Config, PyJSON, Redact}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Secrets.Store, as: SecretsStore
  alias ActorBox.Profiles.LLMStore
  alias ActorBox.Settings.{Migrations, Model, Store, Validators}

  # The form schemas, as the Python server serves them
  # (scripts/fixtures/gen_settings_schemas.py).
  @external_resource "priv/python/agent_settings_schema.json"
  @external_resource "priv/python/conversation_settings_schema.json"
  @agent_schema File.read!("priv/python/agent_settings_schema.json")
  @conversation_schema File.read!("priv/python/conversation_settings_schema.json")

  @profile_name "^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"
  @uuid "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"
  # pydantic matches patterns with Rust's regex, where `$` is only the end.
  @profile_name_re Regex.compile!(String.replace_suffix(@profile_name, "$", "\\z"))
  @uuid_re Regex.compile!(String.replace_suffix(@uuid, "$", "\\z"))

  @update_fields [
    {"agent_settings_diff", :dict},
    {"conversation_settings_diff", :dict},
    {"misc_settings_diff", :dict},
    {"active_profile", {@profile_name, @profile_name_re}},
    {"active_agent_profile_id", {@uuid, @uuid_re}},
    {"active_meta_profile", {@profile_name, @profile_name_re}}
  ]
  @pointers ~w(active_profile active_agent_profile_id active_meta_profile)

  @unreadable "Settings file is corrupted or encrypted with a different key"
  @key_hint "restore that key as OH_SECRET_KEY or add it to OH_PREVIOUS_SECRET_KEYS"
  @secret_name_error "Invalid secret name format. Must start with a letter, contain only letters, numbers, and underscores, and be 1-64 characters long."

  ## Schemas

  def agent_schema, do: {:raw_json, 200, @agent_schema}
  def conversation_schema, do: {:raw_json, 200, @conversation_schema}

  ## GET /api/settings

  @doc "`get_settings`. `expose` is the first `X-Expose-Secrets` value, if any."
  def get_settings(principal, expose, client) do
    with {:ok, mode} <- parse_expose(expose),
         {:ok, settings} <- load_settings() do
      log_access(settings, mode, client)

      try do
        agent = Model.dump(Model.get(settings, "agent_settings"), dump_mode(mode))
        # Headers can carry account ids (e.g. chatgpt-account-id).
        agent = if principal.role == :read, do: without_llm_headers(agent), else: agent
        {:json, 200, response(settings, agent)}
      rescue
        Model.MissingCipherError ->
          {:server_error, 503,
           "Encryption not available: OH_SECRET_KEY is not configured. Cannot return encrypted secrets."}
      end
    end
  end

  # parse_expose_secrets_header: "" absent, "true" the legacy alias of
  # "encrypted", anything else but the two modes a 400.
  @doc false
  def parse_expose(nil), do: {:ok, nil}

  def parse_expose(value) do
    case value |> String.downcase() |> Validators.py_strip() do
      "" ->
        {:ok, nil}

      "true" ->
        {:ok, "encrypted"}

      mode when mode in ["encrypted", "plaintext"] ->
        {:ok, mode}

      other ->
        {:error,
         {:json, 400,
          %{
            detail:
              "Invalid X-Expose-Secrets header value: '#{other}'. Valid values are: 'encrypted', 'plaintext'."
          }}}
    end
  end

  defp dump_mode(nil), do: :redact
  defp dump_mode("plaintext"), do: :plaintext
  defp dump_mode("encrypted"), do: {:encrypted, cipher()}

  defp log_access(settings, mode, client) do
    message =
      if mode == "plaintext",
        do: "Settings accessed with PLAINTEXT secrets",
        else: "Settings accessed"

    metadata = [
      client_host: client,
      expose_mode: mode || "redacted",
      has_llm_api_key: llm_api_key_is_set?(settings)
    ]

    if mode == "plaintext",
      do: Logger.warning(message, metadata),
      else: Logger.info(message, metadata)
  end

  # store.load_existing() or PersistedSettings().
  defp load_settings do
    case Store.load_existing(settings_store()) do
      {:ok, nil} -> {:ok, elem(Model.default(), 1)}
      {:ok, settings} -> {:ok, settings}
      {:error, {:unreadable, _}} -> {:error, {:json, 409, %{detail: @unreadable}}}
      {:error, reason} -> {:error, {:unhandled, os_error(reason, Store.path(settings_store()))}}
    end
  end

  # SettingsResponse, in its field order.
  defp response(settings, agent_dump) do
    PyJSON.object(
      agent_settings: agent_dump,
      conversation_settings: Model.dump(Model.get(settings, "conversation_settings"), :redact),
      llm_api_key_is_set: llm_api_key_is_set?(settings),
      active_profile: Model.get(settings, "active_profile"),
      active_agent_profile_id: Model.get(settings, "active_agent_profile_id"),
      active_meta_profile: Model.get(settings, "active_meta_profile"),
      misc_settings: Model.get(settings, "misc_settings")
    )
  end

  defp llm_api_key_is_set?(settings) do
    agent = Model.get(settings, "agent_settings")

    agent.name in ["OpenHandsAgentSettings", "LLMAgentSettings"] and
      case Model.get(Model.get(agent, "llm"), "api_key") do
        key when is_binary(key) -> Validators.py_strip(key) != ""
        _ -> false
      end
  end

  @doc "`without_llm_headers`: no `extra_headers` on an object with `model` and `usage_id`."
  def without_llm_headers(%Object{pairs: pairs} = data) do
    llm? = Object.has_key?(data, "model") and Object.has_key?(data, "usage_id")

    %Object{
      pairs:
        for({k, v} <- pairs, not (llm? and k == "extra_headers"), do: {k, without_llm_headers(v)})
    }
  end

  def without_llm_headers(list) when is_list(list), do: Enum.map(list, &without_llm_headers/1)
  def without_llm_headers(value), do: value

  ## PATCH /api/settings

  @doc "`update_settings`."
  def update_settings(body, client) do
    with {:ok, payload} <- validate_update(body),
         update_data = update_data(payload),
         :ok <- if(update_data == %{}, do: {:error, no_update()}, else: :ok),
         :ok <- require_pointer_targets(update_data) do
      apply_update(update_data, client, 200, nil)
    end
  end

  defp no_update do
    {:json, 400,
     %{
       detail:
         "At least one of agent_settings_diff, conversation_settings_diff, misc_settings_diff, active_profile, active_agent_profile_id, or active_meta_profile must be provided"
     }}
  end

  # payload.model_dump(exclude_none=True), with the pointers the client sent
  # (null included) added back.
  defp update_data(payload) do
    Enum.reduce(payload, %{}, fn {key, value}, acc ->
      if value != nil or key in @pointers, do: Map.put(acc, key, value), else: acc
    end)
  end

  # SettingsUpdateRequest: three optional dicts (any content) and three
  # optional pointers with patterns; unknown keys ignored.
  defp validate_update(%Object{} = body) do
    {payload, errors} =
      Enum.reduce(@update_fields, {[], []}, fn {field, kind}, {payload, errors} ->
        case Object.fetch(body, field) do
          :error ->
            {payload, errors}

          {:ok, value} ->
            case check_update_field(kind, value, [field]) do
              :ok -> {[{field, value} | payload], errors}
              {:error, error} -> {payload, [error | errors]}
            end
        end
      end)

    if errors == [],
      do: {:ok, Enum.reverse(payload)},
      else:
        {:error,
         {:json, 422,
          PyJSON.object(
            detail:
              errors |> Enum.reverse() |> Enum.map(&ActorBox.Schema.render_error(&1, "body"))
          )}}
  end

  defp validate_update(body), do: validate_body_shape("SettingsUpdateRequest", body)

  defp check_update_field(_kind, nil, _loc), do: :ok
  defp check_update_field(:dict, %Object{}, _loc), do: :ok

  defp check_update_field(:dict, value, loc),
    do:
      {:error,
       %{type: "dict_type", loc: loc, msg: "Input should be a valid dictionary", input: value}}

  defp check_update_field({pattern, regex}, value, loc) when is_binary(value) do
    if Regex.match?(regex, value),
      do: :ok,
      else:
        {:error,
         %{
           type: "string_pattern_mismatch",
           loc: loc,
           msg: "String should match pattern '#{pattern}'",
           input: value,
           ctx: PyJSON.object(pattern: pattern)
         }}
  end

  defp check_update_field(_pattern, value, loc),
    do:
      {:error,
       %{type: "string_type", loc: loc, msg: "Input should be a valid string", input: value}}

  # _require_pointer_targets.
  defp require_pointer_targets(update_data) do
    with :ok <- agent_profile_target(update_data["active_agent_profile_id"]) do
      meta_profile_target(update_data["active_meta_profile"])
    end
  end

  defp agent_profile_target(nil), do: :ok

  defp agent_profile_target(id) do
    case agent_profile_name_for_id(id) do
      nil -> {:error, {:json, 404, %{detail: "Agent profile with id '#{id}' not found"}}}
      :deferred -> {:error, deferred("agent profiles")}
    end
  end

  defp meta_profile_target(nil), do: :ok

  defp meta_profile_target(name) do
    dir = Path.join(Store.default_dir(), "meta-profiles")
    File.mkdir_p(dir)
    path = Path.join(dir, String.replace_suffix(name, ".json", "") <> ".json")

    with {:ok, bytes} <- File.read(path),
         {:ok, data} <- PyJSON.decode(bytes),
         {:ok, _} <- Model.validate("MetaProfile", data) do
      :ok
    else
      {:error, :enoent} -> {:error, {:json, 404, %{detail: "Meta-profile '#{name}' not found"}}}
      _ -> {:error, deferred("meta-profiles that do not load")}
    end
  end

  # PROFILE_NAME_PATTERN of the agent-profile store.
  @profile_name ~r/^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/

  # AgentProfileStore.name_for_id over list_summaries: the first stored
  # profile, in file-name order, whose `str(data.get("id"))` is the asked id.
  # Files with an invalid name, unreadable or corrupt JSON, or a non-object
  # top level are skipped, as Python skips them. A match answers :deferred:
  # loading the profile comes with the agent-profile store.
  # The lookup takes the store's lock, whose file Python's FileLock leaves.
  defp agent_profile_name_for_id(id) do
    dir = Path.join(Store.default_dir(), "agent-profiles")
    File.mkdir_p(dir)
    File.touch(Path.join(dir, ".agent-profiles.lock"))

    dir
    |> File.ls!()
    |> Enum.filter(&String.ends_with?(&1, ".json"))
    |> Enum.sort()
    |> Enum.find_value(fn file ->
      name = String.replace_suffix(file, ".json", "")

      if Regex.match?(@profile_name, name) and stored_id(Path.join(dir, file)) == id,
        do: :deferred
    end)
  end

  # `str(data.get("id"))` for a stored profile, or :skip. `read_text` keeps a
  # byte-order mark, which `json.loads` then refuses.
  defp stored_id(path) do
    with {:ok, bytes} <- File.read(path),
         false <- String.starts_with?(bytes, <<0xEF, 0xBB, 0xBF>>),
         {:ok, %PyJSON.Object{} = data} <- PyJSON.decode(bytes) do
      py_str(PyJSON.Object.get(data, "id"))
    else
      _ -> :skip
    end
  end

  defp py_str(value) when is_binary(value), do: value
  defp py_str(nil), do: "None"
  defp py_str(true), do: "True"
  defp py_str(false), do: "False"
  defp py_str(value) when is_integer(value), do: Integer.to_string(value)

  defp py_str(value) when is_float(value) or value in [:nan, :inf, :neg_inf],
    do: PyJSON.float_repr(value)

  # str() of a list or dict: never a stored id anyone asks for by name.
  defp py_str(_value), do: :skip

  defp deferred(what),
    do:
      {:json, 501,
       %{detail: "Not implemented in actor-box yet: #{what} (the profile stores are not ported)"}}

  # _apply_settings_update: the active profile's LLM, then the update under
  # the store's lock, with `before` run on the loaded settings first.
  defp apply_update(update_data, client, status, before) do
    # Python builds the LLM profile store here, which creates its folders.
    profile_store = LLMStore.new(Store.default_dir())

    with {:ok, profile_llm} <- load_active_profile_llm(profile_store, update_data) do
      context = if cipher(), do: %{cipher: cipher()}, else: %{}

      result =
        try do
          Store.update(settings_store(), fn settings ->
            if before, do: before.(settings)
            applied = with_profile_llm(update_data, profile_llm, settings)
            Process.put({__MODULE__, :applied}, applied)

            case apply_payload(settings, applied, context) do
              {:ok, updated} -> updated
              :invalid -> throw({:update, :invalid})
            end
          end)
        catch
          {:update, reason} -> {:error, reason}
        end

      applied = Process.delete({__MODULE__, :applied}) || update_data

      case result do
        {:ok, settings} ->
          Logger.info("Settings updated",
            client_host: client,
            agent_settings_modified: Map.has_key?(applied, "agent_settings_diff"),
            conversation_settings_modified:
              Map.has_key?(update_data, "conversation_settings_diff"),
            misc_settings_modified: Map.has_key?(update_data, "misc_settings_diff")
          )

          # Telemetry consent would be re-resolved here
          # (notify_misc_settings_changed); actor-box sends no telemetry.
          {:json, status,
           response(settings, Model.dump(Model.get(settings, "agent_settings"), :redact))}

        {:error, :invalid} ->
          Logger.warning("Settings update validation failed", client_host: client)
          {:json, 422, %{detail: "Settings validation failed"}}

        {:error, {:refused, message}} ->
          Logger.error("Settings update blocked: #{message}")
          {:json, 409, %{detail: "#{@unreadable}: #{@key_hint}"}}

        {:error, {:domain, response}} ->
          response

        {:error, _posix} ->
          Logger.error("Settings update failed - file I/O error")
          {:server_error, 500, "Failed to update settings"}
      end
    end
  end

  # _load_active_profile_llm: only when a profile is named and the diff has
  # no `llm` of its own. Loaded strictly, the provider connection resolved.
  defp load_active_profile_llm(profile_store, update_data) do
    name = update_data["active_profile"]
    agent_diff = update_data["agent_settings_diff"]
    explicit_llm? = match?(%Object{}, agent_diff) and Object.has_key?(agent_diff, "llm")

    if Validators.truthy?(name) and not explicit_llm? do
      profile_store
      |> LLMStore.load(name, cipher(), strict: true)
      |> ActorBox.Profiles.API.load_error(name)
    else
      {:ok, nil}
    end
  end

  # _with_profile_llm: the profile's LLM, dumped in plaintext, as the
  # diff's `llm`, unless the agent settings (after the diff) are ACP.
  defp with_profile_llm(update_data, nil, _settings), do: update_data

  defp with_profile_llm(update_data, llm, settings) do
    agent_diff =
      case update_data["agent_settings_diff"] do
        %Object{} = diff -> diff
        _ -> %Object{}
      end

    kind = Object.get(agent_diff, "agent_kind")

    kind =
      if Validators.truthy?(kind),
        do: kind,
        else: Model.get(Model.get(settings, "agent_settings"), "agent_kind")

    if kind == "acp",
      do: update_data,
      else:
        Map.put(
          update_data,
          "agent_settings_diff",
          Object.put(agent_diff, "llm", Model.dump(llm, :plaintext))
        )
  end

  @doc """
  `PersistedSettings.update(payload, context=...)`: every diff validated
  before anything changes; `{:ok, settings}` or `:invalid` (Python's
  sanitized `ValueError`).
  """
  def apply_payload(settings, update_data, context) do
    with {:ok, agent} <- agent_diff(settings, update_data["agent_settings_diff"], context),
         {:ok, conversation} <-
           conversation_diff(settings, update_data["conversation_settings_diff"]) do
      misc =
        case update_data["misc_settings_diff"] do
          %Object{} = diff -> deep_merge(Model.get(settings, "misc_settings"), diff, false)
          _ -> nil
        end

      settings =
        settings
        |> put_if("agent_settings", agent)
        |> put_if("conversation_settings", conversation)
        |> put_if("misc_settings", misc)

      settings =
        Enum.reduce(~w(active_profile active_agent_profile_id), settings, fn key, acc ->
          if Map.has_key?(update_data, key), do: Model.put(acc, key, update_data[key]), else: acc
        end)

      settings =
        if Map.has_key?(update_data, "active_meta_profile"),
          do: apply_meta_profile(settings, update_data["active_meta_profile"]),
          else: settings

      {:ok, clear_meta_profile_if_unsupported(settings)}
    end
  end

  defp put_if(settings, _field, nil), do: settings
  defp put_if(settings, field, value), do: Model.put(settings, field, value)

  # apply_agent_settings_diff.
  defp agent_diff(_settings, nil, _context), do: {:ok, nil}

  defp agent_diff(settings, %Object{pairs: []}, _context),
    do: {:ok, Model.get(settings, "agent_settings")}

  defp agent_diff(settings, %Object{} = diff, context) do
    base = Model.get(settings, "agent_settings")
    merge_base = Model.dump(base, :plaintext)
    new_kind = Object.get(diff, "agent_kind")

    merge_base =
      if Validators.truthy?(new_kind) and new_kind != Model.get(base, "agent_kind"),
        do: %Object{pairs: [{"agent_kind", new_kind} | server_wide(merge_base).pairs]},
        else: merge_base

    case Model.validate_agent_settings(merge_patch(merge_base, diff), context) do
      {:ok, agent} -> {:ok, agent}
      {:error, _} -> :invalid
    end
  rescue
    _ -> :invalid
  catch
    _ -> :invalid
  end

  # _server_wide_settings: what survives a kind switch.
  defp server_wide(dumped) do
    {:ok, mcp} = Object.fetch(dumped, "mcp_config")
    carried = %Object{pairs: [{"mcp_config", mcp}]}

    context = Object.get(dumped, "agent_context")

    carried =
      if Validators.truthy?(context) and Validators.truthy?(Object.get(context, "load_memory")),
        do: Object.put(carried, "agent_context", PyJSON.object(load_memory: true)),
        else: carried

    {:ok, verification} = Object.fetch(dumped, "verification")
    {:ok, key} = Object.fetch(verification, "critic_api_key")

    if Validators.truthy?(key),
      do: Object.put(carried, "verification", PyJSON.object(critic_api_key: key)),
      else: carried
  end

  # ConversationSettings.from_persisted(_deep_merge(dump, diff)).
  defp conversation_diff(_settings, nil), do: {:ok, nil}

  defp conversation_diff(settings, %Object{} = diff) do
    merged =
      deep_merge(Model.dump(Model.get(settings, "conversation_settings"), :redact), diff, false)

    with {:ok, payload} <- Migrations.conversation_settings(merged),
         {:ok, conversation} <- Model.validate("ConversationSettings", payload) do
      {:ok, conversation}
    else
      _ -> :invalid
    end
  rescue
    _ -> :invalid
  catch
    _ -> :invalid
  end

  defp routing?(settings),
    do: "active_meta_profile" in Model.meta(Model.get(settings, "agent_settings").name).fields

  # _apply_active_meta_profile.
  defp apply_meta_profile(settings, name) do
    if routing?(settings) do
      agent =
        settings
        |> Model.get("agent_settings")
        |> Model.put("active_meta_profile", name)
        |> Model.put("enable_classify_and_switch_llm_tool", name != nil)

      settings |> Model.put("active_meta_profile", name) |> Model.put("agent_settings", agent)
    else
      Model.put(settings, "active_meta_profile", nil)
    end
  end

  defp clear_meta_profile_if_unsupported(settings) do
    if not routing?(settings) and Model.get(settings, "active_meta_profile") != nil,
      do: Model.put(settings, "active_meta_profile", nil),
      else: settings
  end

  @doc """
  `_deep_merge`: nested maps merge; a `null` inside a nested map deletes the
  entry; at the top level a `null` is kept; a key new to `base` is assigned
  as it is.
  """
  def deep_merge(%Object{} = base, %Object{pairs: overlay}, unset_nulls) do
    Enum.reduce(overlay, base, fn {key, value}, acc ->
      current = Object.get(acc, key)

      cond do
        value == nil and unset_nulls ->
          Object.delete(acc, key)

        match?(%Object{}, current) and match?(%Object{}, value) ->
          Object.put(acc, key, deep_merge(current, value, true))

        true ->
          Object.put(acc, key, value)
      end
    end)
  end

  @doc "`_merge_patch` (RFC 7386): `null` deletes at every level."
  def merge_patch(%Object{} = base, %Object{pairs: diff}) do
    Enum.reduce(diff, base, fn {key, value}, acc ->
      current = Object.get(acc, key)

      cond do
        value == nil ->
          Object.delete(acc, key)

        match?(%Object{}, value) and match?(%Object{}, current) ->
          Object.put(acc, key, merge_patch(current, value))

        true ->
          Object.put(acc, key, value)
      end
    end)
  end

  ## MCP servers

  @doc "`create_mcp_server` (201)."
  def create_mcp_server(key, body, client) do
    with {:ok, server} <- validate_model("MCPServer", body) do
      data = mcp_update(key, Model.dump(server, :plaintext))

      apply_update(data, client, 201, fn settings ->
        if Object.has_key?(mcp_config(settings), key),
          do:
            throw(
              {:update, {:domain, {:json, 409, %{detail: "MCP server '#{key}' already exists"}}}}
            )
      end)
    end
  end

  @doc "`patch_mcp_server`: only the fields sent (`exclude_unset`)."
  def patch_mcp_server(key, body, client) do
    with {:ok, patch} <- validate_model("MCPServerPatch", body) do
      sent = Object.keys(body)

      patch_data = %Object{
        pairs:
          for(
            {field, value} <- patch.fields,
            field in sent,
            do: {field, Model.dump(value, :plaintext)}
          )
      }

      apply_update(mcp_update(key, patch_data), client, 200, &require_mcp_server(&1, key))
    end
  end

  @doc "`delete_mcp_server`."
  def delete_mcp_server(key, client),
    do: apply_update(mcp_update(key, nil), client, 200, &require_mcp_server(&1, key))

  defp mcp_update(key, value),
    do: %{"agent_settings_diff" => PyJSON.object(mcp_config: %Object{pairs: [{key, value}]})}

  defp mcp_config(settings),
    do: settings |> Model.get("agent_settings") |> Model.get("mcp_config")

  defp require_mcp_server(settings, key) do
    unless Object.has_key?(mcp_config(settings), key),
      do:
        throw({:update, {:domain, {:json, 404, %{detail: "MCP server '#{key}' was not found"}}}})
  end

  ## Secrets

  @doc "`list_secrets`, optionally scoped by an agent profile."
  def list_secrets(agent_profile_id, client) do
    # Python builds the agent-profile store for this route, which creates its folder.
    File.mkdir_p(Path.join(Store.default_dir(), "agent-profiles"))

    with {:ok, secrets} <- load_secrets(),
         :ok <- secret_scope(agent_profile_id) do
      Logger.info("Secrets list accessed",
        client_host: client,
        secret_count: length(secrets || [])
      )

      items =
        for {name, %{description: description}} <- secrets || [],
            do: secret_item(name, description)

      {:json, 200, PyJSON.object(secrets: items)}
    end
  end

  defp load_secrets do
    case SecretsStore.load(secrets_store()) do
      {:ok, secrets} ->
        {:ok, secrets}

      {:error, reason} ->
        {:error, {:unhandled, os_error(reason, SecretsStore.path(secrets_store()))}}
    end
  end

  defp secret_scope(nil), do: :ok

  defp secret_scope(id) do
    case agent_profile_name_for_id(id) do
      nil -> {:error, {:json, 404, %{detail: "Agent profile not found"}}}
      :deferred -> {:error, deferred("agent profiles")}
    end
  end

  defp secret_item(name, description),
    do: PyJSON.object(name: name, description: description, scope: nil, scope_description: nil)

  @doc "`get_secret_value`: the raw value as text."
  def get_secret_value(name, client) do
    with :ok <- check_secret_name(name) do
      case SecretsStore.get_secret(secrets_store(), name) do
        {:ok, nil} ->
          Logger.warning("Secret access failed - not found",
            secret_name: name,
            client_host: client
          )

          {:json, 404, %{detail: "Secret not found"}}

        {:ok, value} ->
          Logger.info("Secret accessed", secret_name: name, client_host: client)
          {:text, 200, value}

        {:error, reason} ->
          {:unhandled, os_error(reason, SecretsStore.path(secrets_store()))}
      end
    end
  end

  @doc "`create_secret` (an upsert)."
  def create_secret(body, client) do
    with {:ok, request} <- validate_model("SecretCreateRequest", body),
         name = Model.get(request, "name"),
         :ok <- check_secret_name(name) do
      description = Model.get(request, "description")

      case SecretsStore.set_secret(
             secrets_store(),
             name,
             Model.get(request, "value"),
             description
           ) do
        :ok ->
          Logger.info("Secret created/updated", secret_name: name, client_host: client)
          {:json, 200, secret_item(name, description)}

        {:error, :refused} ->
          Logger.error("Secret create blocked: the secrets file cannot be loaded")

          {:server_error, 500,
           "Secrets file is corrupted or encrypted with a different key: #{@key_hint}"}

        {:error, _posix} ->
          Logger.error("Failed to save secret - file I/O error")
          {:server_error, 500, "Failed to save secret"}
      end
    end
  end

  @doc "`delete_secret`."
  def delete_secret(name, client) do
    with :ok <- check_secret_name(name) do
      case SecretsStore.delete_secret(secrets_store(), name) do
        {:ok, true} ->
          Logger.info("Secret deleted", secret_name: name, client_host: client)
          {:json, 200, %{deleted: true}}

        {:ok, false} ->
          Logger.warning("Secret deletion failed - not found",
            secret_name: name,
            client_host: client
          )

          {:json, 404, %{detail: "Secret not found"}}

        {:error, :refused} ->
          Logger.error("Secret delete blocked: the secrets file cannot be loaded")

          {:server_error, 500,
           "Secrets file is corrupted or encrypted with a different key: #{@key_hint}"}

        {:error, reason} ->
          {:unhandled, os_error(reason, SecretsStore.path(secrets_store()))}
      end
    end
  end

  defp check_secret_name(name) do
    if SecretsStore.valid_name?(name),
      do: :ok,
      else: {:error, {:json, 422, %{detail: @secret_name_error}}}
  end

  ## Request bodies validated by the settings models

  defp validate_model(name, %Object{} = body) do
    case Model.validate(name, body) do
      {:ok, model} ->
        {:ok, model}

      {:error, {:validation, errors}} ->
        {:error, {:json, 422, PyJSON.object(detail: Enum.map(errors, &render_error/1))}}

      {:error, {:exception, type, message}} ->
        {:error, {:unhandled, "#{type}: #{message}"}}
    end
  end

  defp validate_model(name, body), do: validate_body_shape(name, body)

  # A missing body, bytes, or JSON that is not an object.
  defp validate_body_shape(name, body) when body == nil or is_tuple(body) do
    {:error, status, out} = Body.validate(name, body)
    {:error, {:json, status, out}}
  end

  defp validate_body_shape(_name, body) do
    error = %{
      type: "model_attributes_type",
      loc: [],
      msg: "Input should be a valid dictionary or object to extract fields from",
      input: body
    }

    {:error, {:json, 422, PyJSON.object(detail: [ActorBox.Schema.render_error(error, "body")])}}
  end

  # A pydantic error as the server's 422 handler shows it: under "body", the
  # input sanitized, a ValueError in ctx as its message.
  defp render_error(error) do
    ctx =
      case error do
        %{type: "value_error", msg: "Value error, " <> message} -> PyJSON.object(error: message)
        %{ctx: ctx} -> ctx
        _ -> nil
      end

    pairs = [
      type: error.type,
      loc: ["body" | error.loc],
      msg: error.msg,
      input: Redact.sanitize(Model.dump(error.input, :plaintext))
    ]

    PyJSON.object(if ctx, do: pairs ++ [ctx: ctx], else: pairs)
  end

  ## Stores

  defp cipher, do: Cipher.from_config(Config.current())
  defp settings_store, do: Store.new(Store.default_dir(), cipher())
  defp secrets_store, do: SecretsStore.new(Store.default_dir(), cipher())

  # str(OSError): "[Errno N] <strerror>: '<path>'".
  defp os_error(reason, path), do: "#{:file.format_error(reason)}: '#{path}'"
end
