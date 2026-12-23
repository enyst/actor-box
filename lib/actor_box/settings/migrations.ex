defmodule ActorBox.Settings.Migrations do
  @moduledoc """
  The persisted-settings migrations of the SDK
  (`openhands/sdk/settings/model.py`), on decoded JSON: agent settings from
  schema version 0 to the current one, and conversation settings from 0 to 1.

  `agent_settings/2` and `conversation_settings/1` return `{:ok, payload}`
  or `{:value_error, message}` (a `ValueError`, which pydantic reports as a
  `value_error`); a `TypeError` is thrown as `{:abort, {:exception, ...}}`,
  since pydantic lets it escape.
  """

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.{Model, Validators}

  @linear_sse "https://mcp.linear.app/sse"
  @linear_shttp "https://mcp.linear.app/mcp"
  @retired ~w(enable_sub_agents enable_switch_llm_tool)
  @openhands_prefix "openhands/"
  @proxy_prefix "litellm_proxy/"
  @proxy_bases ["https://llm-proxy.app.all-hands.dev", "https://llm-proxy.app.all-hands.dev/v1"]

  @doc """
  `_migrate_agent_settings_payload(data, persisted=...)`. A payload without
  `schema_version` that is not persisted is a request: removed inputs are
  refused, and the tool-switch migrations (7 to 9) only bump the version.
  """
  def agent_settings(%Object{} = payload, persisted) do
    request? = not persisted and Object.get(payload, "schema_version") == nil
    removed = if request?, do: removed_inputs(payload), else: []

    if removed != [] do
      {:value_error, "Removed agent settings: " <> Enum.join(Enum.sort(removed), ", ")}
    else
      migrations = if request?, do: &request_step/2, else: &agent_step/2
      current = Model.constants()["agent_settings_schema_version"]
      apply_migrations(payload, current, migrations, "AgentSettings")
    end
  end

  def agent_settings(_payload, _persisted),
    do:
      throw(
        {:abort,
         {:exception, "TypeError", "Persisted settings payload must be a mapping or BaseModel."}}
      )

  @doc "`ConversationSettings.from_persisted`'s migrations."
  def conversation_settings(%Object{} = payload) do
    current = Model.constants()["conversation_settings_schema_version"]

    apply_migrations(
      payload,
      current,
      fn 0, p -> Object.put(p, "schema_version", 1) end,
      "ConversationSettings"
    )
  end

  defp removed_inputs(payload) do
    removed = Enum.filter(@retired, &Object.has_key?(payload, &1))

    if Object.get(payload, "agent_kind") == "acp" and Object.has_key?(payload, "llm"),
      do: ["llm" | removed],
      else: removed
  end

  # _apply_persisted_migrations.
  defp apply_migrations(payload, current, step, name) do
    version =
      case Object.get(payload, "schema_version", 0) do
        nil ->
          0

        v when is_integer(v) ->
          v

        v ->
          throw(
            {:abort,
             {:exception, "TypeError",
              "#{name} schema_version must be an integer, got #{Validators.py_type(v)}."}}
          )
      end

    cond do
      version < 0 ->
        {:value_error, "#{name} schema_version must be non-negative."}

      version > current ->
        {:value_error,
         "#{name} schema_version #{version} is newer than supported version #{current}."}

      true ->
        {:ok, migrate(payload, version, current, step)}
    end
  end

  defp migrate(payload, version, current, _step) when version >= current, do: payload

  defp migrate(payload, version, current, step) do
    payload = step.(version, payload)
    migrate(payload, Object.get(payload, "schema_version"), current, step)
  end

  defp request_step(version, payload) when version in [7, 8, 9],
    do: Object.put(payload, "schema_version", version + 1)

  defp request_step(version, payload), do: agent_step(version, payload)

  # _migrate_agent_settings_v0_to_v1 ... _v10_to_v11.
  defp agent_step(0, p),
    do: p |> Object.put("schema_version", 1) |> Object.put_new("agent_kind", "openhands")

  defp agent_step(1, p) do
    p = Object.put(p, "schema_version", 2)
    if Object.get(p, "agent_kind") == "llm", do: Object.put(p, "agent_kind", "openhands"), else: p
  end

  defp agent_step(2, p) do
    p =
      case Object.get(p, "verification") do
        %Object{} = v ->
          Object.put(
            p,
            "verification",
            v |> Object.delete("confirmation_mode") |> Object.delete("security_analyzer")
          )

        _ ->
          p
      end

    Object.put(p, "schema_version", 3)
  end

  defp agent_step(3, p) do
    p =
      case Object.get(p, "llm") do
        %Object{} = llm -> Object.put(p, "llm", canonicalize_openhands_llm(llm))
        _ -> p
      end

    Object.put(p, "schema_version", 4)
  end

  defp agent_step(4, p) do
    p =
      case Object.get(p, "mcp_config") do
        %Object{} = config -> Object.put(p, "mcp_config", mcp_config_to_server_map(config))
        _ -> p
      end

    Object.put(p, "schema_version", 5)
  end

  defp agent_step(5, p) do
    p =
      case Object.get(p, "llm") do
        %Object{} = llm -> Object.put(p, "llm", Object.delete(llm, "modify_params"))
        _ -> p
      end

    Object.put(p, "schema_version", 6)
  end

  defp agent_step(6, p) do
    p = if Object.get(p, "agent_kind") == "acp", do: Object.delete(p, "llm"), else: p
    Object.put(p, "schema_version", 7)
  end

  defp agent_step(7, p) do
    p =
      if Object.get(p, "agent_kind", "openhands") == "acp",
        do: drop_retired(p),
        else: fold_retired(p)

    Object.put(p, "schema_version", 8)
  end

  defp agent_step(8, p) do
    migrated = drop_retired(p)

    migrated =
      if Object.get(p, "agent_kind", "openhands") == "acp",
        do: Object.delete(migrated, "llm"),
        else: migrated

    Object.put(migrated, "schema_version", 9)
  end

  defp agent_step(9, p) do
    p =
      case Object.get(p, "mcp_config") do
        %Object{} = config ->
          Object.put(p, "mcp_config", drop_mcp_servers_without_endpoint(config))

        _ ->
          p
      end

    Object.put(p, "schema_version", 10)
  end

  defp agent_step(10, p) do
    p =
      if Object.has_key?(p, "llm"),
        do: Object.put(p, "llm", rename_log_completions(Object.get(p, "llm"))),
        else: p

    p =
      case Object.get(p, "meta_profile_llms") do
        %Object{pairs: pairs} ->
          Object.put(p, "meta_profile_llms", %Object{
            pairs: Enum.map(pairs, fn {k, v} -> {k, rename_log_completions(v)} end)
          })

        _ ->
          p
      end

    Object.put(p, "schema_version", 11)
  end

  defp rename_log_completions(%Object{} = llm) do
    if Object.has_key?(llm, "log_completions") do
      {legacy, renamed} = Object.pop(llm, "log_completions")
      Object.put_new(renamed, "log_completions_to_file", legacy)
    else
      llm
    end
  end

  defp rename_log_completions(llm), do: llm

  ## Retired tool switches (openhands/sdk/tool/defaults.py)

  @doc "`drop_retired_tool_switches`."
  def drop_retired(p), do: Enum.reduce(@retired, p, &Object.delete(&2, &1))

  @doc "`fold_retired_tool_switches(payload)`, sparse=False, enable_browser=True."
  def fold_retired(payload) do
    {sub_agents, folded} = pop_switch(payload, "enable_sub_agents", false)
    {switch_llm, folded} = pop_switch(folded, "enable_switch_llm_tool", true)
    tools = Object.get(folded, "tools")

    cond do
      tools != nil and not is_list(tools) ->
        folded

      true ->
        {tools, folded} =
          if tools == [], do: {nil, Object.put(folded, "tools", nil)}, else: {tools, folded}

        if tools == nil and not sub_agents and switch_llm != false do
          folded
        else
          c = Model.constants()

          entries =
            if tools == nil do
              names = c["default_exec_tool_names"] ++ [c["browser_tool_name"]]
              names = if sub_agents, do: names ++ [c["sub_agent_tool_name"]], else: names
              Enum.map(names, &tool/1)
            else
              Enum.map(tools, &Model.nested!("Tool", &1, %{}))
            end

          Object.put(folded, "tools", toggle(entries, c["switch_llm_tool_name"], switch_llm))
        end
    end
  end

  defp pop_switch(payload, key, default) do
    if Object.has_key?(payload, key) do
      {value, payload} = Object.pop(payload, key)
      {Validators.bool!(value), payload}
    else
      {default, payload}
    end
  end

  defp tool(name), do: Model.nested!("Tool", PyJSON.object(name: name), %{})

  defp toggle(entries, name, false),
    do: Enum.reject(entries, &(canonical_tool_name(Model.get(&1, "name")) == name))

  defp toggle(entries, name, true) do
    if Enum.any?(entries, &(canonical_tool_name(Model.get(&1, "name")) == name)),
      do: entries,
      else: entries ++ [tool(name)]
  end

  @doc """
  `canonical_tool_name`: a built-in's class name collapses to its tool name.
  The tool registry is not consulted (a registered tool that takes a
  built-in's name is not modelled).
  """
  def canonical_tool_name(name) do
    builtins = Model.constants()["builtin_tools"].pairs

    case List.keyfind(builtins, name, 0) || Enum.find(builtins, fn {_, tool} -> tool == name end) do
      {_class, tool_name} -> tool_name
      nil -> name
    end
  end

  ## LLM

  @doc "`canonicalize_openhands_llm_payload`."
  def canonicalize_openhands_llm(payload) do
    model = Object.get(payload, "model")
    base_url = Object.get(payload, "base_url")
    base_url = if is_binary(base_url), do: base_url, else: nil

    cond do
      not is_binary(model) ->
        payload

      String.starts_with?(model, @openhands_prefix) ->
        if proxy_base_url?(base_url), do: Object.delete(payload, "base_url"), else: payload

      not (String.starts_with?(model, @proxy_prefix) and proxy_base_url?(base_url)) ->
        payload

      true ->
        name = String.replace_prefix(model, @proxy_prefix, "")

        if name in Model.constants()["verified_openhands_models"] do
          payload |> Object.put("model", @openhands_prefix <> name) |> Object.delete("base_url")
        else
          payload
        end
    end
  end

  # is_openhands_proxy_base_url: urlsplit, path without trailing slashes,
  # query and fragment dropped.
  defp proxy_base_url?(base_url) when base_url in [nil, ""], do: false

  defp proxy_base_url?(base_url) do
    {scheme, rest} =
      case Regex.run(~r/\A([A-Za-z][A-Za-z0-9+.\-]*):(.*)\z/s, Validators.py_strip(base_url)) do
        [_, scheme, rest] -> {String.downcase(scheme), rest}
        nil -> {"", Validators.py_strip(base_url)}
      end

    {netloc, rest} =
      case rest do
        "//" <> after_slashes ->
          [netloc | _] = String.split(after_slashes, ["/", "?", "#"], parts: 2)
          {netloc, String.replace_prefix(after_slashes, netloc, "")}

        _ ->
          {nil, rest}
      end

    [path | _] = String.split(rest, ["?", "#"], parts: 2)
    path = String.trim_trailing(path, "/")

    normalized =
      if(scheme != "", do: scheme <> ":", else: "") <>
        if(netloc not in [nil, ""], do: "//" <> netloc, else: "") <> path

    normalized in @proxy_bases
  end

  ## MCP

  @doc "`drop_mcp_servers_without_endpoint` (the v9 to v10 migration)."
  def drop_mcp_servers_without_endpoint(%Object{pairs: pairs}) do
    %Object{
      pairs:
        Enum.reject(pairs, fn {_name, server} ->
          match?(%Object{}, server) and not Validators.truthy?(Object.get(server, "command")) and
            not Validators.truthy?(Object.get(server, "url"))
        end)
    }
  end

  @doc "`_migrate_mcp_config_to_server_map` (the v4 to v5 migration)."
  def mcp_config_to_server_map(%Object{} = config) do
    migrated = migrate_mcp_auth_shape(config)

    {server_map, drop_unknown} =
      case Object.get(migrated, "mcpServers") do
        %Object{} = servers -> {servers, true}
        _ -> {migrated, false}
      end

    %Object{
      pairs:
        Enum.map(server_map.pairs, fn
          {name, %Object{} = server} -> {name, migrate_server_auth(server, drop_unknown)}
          {name, server} -> {name, server}
        end)
    }
  end

  defp migrate_mcp_auth_shape(config) do
    case Object.get(config, "mcpServers") do
      %Object{pairs: servers} ->
        linear_exists =
          Enum.any?(servers, fn {_, server} ->
            match?(%Object{}, server) and is_binary(Object.get(server, "url")) and
              String.trim_trailing(Object.get(server, "url"), "/") == @linear_shttp
          end)

        {kept, deferred, _} =
          Enum.reduce(servers, {%Object{}, %Object{}, linear_exists}, fn {name, server},
                                                                         {kept, deferred, exists} ->
            server = migrate_server_auth(server, true)

            if match?(%Object{}, server) and
                 deprecated_linear_sse?(
                   Object.get(server, "url"),
                   Object.get(server, "transport")
                 ) do
              linear = server |> Object.put("url", @linear_shttp) |> Object.delete("transport")

              if exists do
                {kept, deferred, exists}
              else
                target = if auto_key?(name, "sse"), do: "shttp", else: name
                taken = Object.keys(kept) ++ Object.keys(deferred)
                {kept, Object.put(deferred, reserve_key(target, taken), linear), true}
              end
            else
              {Object.put(kept, name, server), deferred, exists}
            end
          end)

        servers = Enum.reduce(deferred.pairs, kept, fn {k, v}, acc -> Object.put(acc, k, v) end)
        Object.put(config, "mcpServers", servers)

      _ ->
        config
    end
  end

  defp deprecated_linear_sse?(url, "sse") when is_binary(url),
    do: url |> String.split("?", parts: 2) |> hd() |> String.trim_trailing("/") == @linear_sse

  defp deprecated_linear_sse?(_, _), do: false

  defp auto_key?(name, base) when is_binary(name) do
    name == base or
      (String.starts_with?(name, base <> "_") and
         String.replace_prefix(name, base <> "_", "") =~ ~r/\A\p{Nd}+\z/u)
  end

  defp auto_key?(_, _), do: false

  defp reserve_key(name, taken) do
    if name in taken,
      do:
        Enum.find_value(
          Stream.iterate(1, &(&1 + 1)),
          &if("#{name}_#{&1}" in taken, do: nil, else: "#{name}_#{&1}")
        ),
      else: name
  end

  # _migrate_mcp_server_auth.
  defp migrate_server_auth(%Object{} = server, drop_unknown) do
    {authentication, migrated} = Object.pop(server, "authentication")
    {oauth_credentials, migrated} = Object.pop(migrated, "oauth_credentials")
    {api_key, migrated} = Object.pop(migrated, "api_key")
    auth = Object.get(migrated, "auth")

    cond do
      match?(%Object{}, auth) ->
        auth =
          if Object.get(auth, "strategy") == "oauth2",
            do: oauth2_auth(auth, authentication, oauth_credentials),
            else: auth

        finish_server(Object.put(migrated, "auth", auth), drop_unknown)

      auth == "oauth" ->
        oauth = PyJSON.object(strategy: "oauth2")

        oauth =
          if authentication != nil,
            do: Object.put(oauth, "authentication", oauth_authentication(authentication)),
            else: oauth

        oauth =
          case merge_oauth_state(nil, oauth_credentials) do
            nil -> oauth
            state -> Object.put(oauth, "state", state)
          end

        finish_server(Object.put(migrated, "auth", oauth), drop_unknown)

      is_binary(auth) and auth != "" ->
        finish_server(
          Object.put(migrated, "auth", PyJSON.object(strategy: "bearer", value: auth)),
          drop_unknown
        )

      is_binary(api_key) and api_key != "" ->
        finish_server(
          Object.put(migrated, "auth", PyJSON.object(strategy: "api_key", value: api_key)),
          drop_unknown
        )

      true ->
        migrated =
          case Object.get(migrated, "headers") do
            %Object{} = headers ->
              case authorization_header(headers) do
                {nil, _} ->
                  migrated

                {header_auth, rest} ->
                  migrated = Object.put(migrated, "auth", header_auth)

                  if rest.pairs != [],
                    do: Object.put(migrated, "headers", rest),
                    else: Object.delete(migrated, "headers")
              end

            _ ->
              migrated
          end

        finish_server(migrated, drop_unknown)
    end
  end

  defp migrate_server_auth(server, _drop_unknown), do: server

  defp oauth2_auth(auth, authentication, oauth_credentials) do
    auth =
      cond do
        authentication != nil and not Object.has_key?(auth, "authentication") ->
          Object.put(auth, "authentication", oauth_authentication(authentication))

        Object.has_key?(auth, "authentication") ->
          Object.put(
            auth,
            "authentication",
            oauth_authentication(Object.get(auth, "authentication"))
          )

        true ->
          auth
      end

    existing = Object.get(auth, "state")
    {credentials, auth} = Object.pop(auth, "credentials")
    legacy = if Validators.truthy?(credentials), do: credentials, else: oauth_credentials

    case merge_oauth_state(existing, legacy) do
      nil -> auth
      state -> Object.put(auth, "state", state)
    end
  end

  defp oauth_authentication(%Object{} = a), do: Object.put_new(a, "type", "oauth")
  defp oauth_authentication(a), do: a

  # _migrate_authorization_header: {auth or nil, the headers left}.
  defp authorization_header(%Object{pairs: pairs} = headers) do
    found =
      Enum.find(pairs, fn {key, value} ->
        String.downcase(key) == "authorization" and is_binary(value) and value != ""
      end)

    case found do
      nil ->
        {nil, headers}

      {key, value} ->
        rest = Object.delete(headers, key)

        case split_once(value) do
          [scheme, token] ->
            if String.downcase(scheme) == "bearer",
              do: {PyJSON.object(strategy: "bearer", value: token), rest},
              else:
                {PyJSON.object(strategy: "header", headers: PyJSON.object([{key, value}])), rest}

          _ ->
            {PyJSON.object(strategy: "header", headers: PyJSON.object([{key, value}])), rest}
        end
    end
  end

  # str.split(None, 1).
  defp split_once(value) do
    trimmed = value |> String.to_charlist() |> Enum.drop_while(&py_space?/1)
    {first, rest} = Enum.split_while(trimmed, &(not py_space?(&1)))
    rest = Enum.drop_while(rest, &py_space?/1)

    case {first, rest} do
      {[], _} -> []
      {first, []} -> [List.to_string(first)]
      {first, rest} -> [List.to_string(first), List.to_string(rest)]
    end
  end

  defp py_space?(c), do: <<c::utf8>> == "" or Validators.blank?(<<c::utf8>>)

  defp finish_server(server, drop_unknown) do
    {typed, server} = Object.pop(server, "type")

    server =
      if not Object.has_key?(server, "transport") and typed != nil,
        do: Object.put(server, "transport", if(typed == "shttp", do: "http", else: typed)),
        else: server

    if drop_unknown do
      known = Model.constants()["mcp_server_fields"]
      %Object{pairs: Enum.filter(server.pairs, fn {k, _} -> k in known end)}
    else
      server
    end
  end

  defp merge_oauth_state(existing, legacy) do
    state = if match?(%Object{}, existing), do: existing, else: %Object{}

    state =
      Enum.reduce(legacy_oauth_credentials(legacy).pairs, state, fn {k, v}, acc ->
        Object.put_new(acc, k, v)
      end)

    if state.pairs == [], do: nil, else: state
  end

  # _migrate_legacy_oauth_credentials: FastMCP's old token cache buckets.
  defp legacy_oauth_credentials(%Object{} = credentials) do
    tokens = bucket(credentials, "mcp-oauth-token", "/tokens")
    client_info = bucket(credentials, "mcp-oauth-client-info", "/client_info")
    expiry = bucket(credentials, "mcp-oauth-token-expiry", "/token_expiry")

    state = %Model{
      name: "MCPOAuthState",
      fields: [
        {"tokens",
         if(Validators.truthy?(tokens), do: Model.nested!("MCPOAuthTokenState", tokens, %{}))},
        {"client_info",
         if(Validators.truthy?(client_info),
           do: Model.nested!("MCPOAuthClientInfoState", client_info, %{})
         )},
        {"token_expires_at", if(Validators.truthy?(expiry), do: expires_at(expiry))}
      ]
    }

    Validators.oauth_plain(state)
  end

  defp legacy_oauth_credentials(_), do: %Object{}

  # MCPOAuthTokenExpiryState.model_validate(value).expires_at
  defp expires_at(value) do
    case Object.get(value, "expires_at") do
      nil ->
        nil

      raw ->
        case ActorBox.Lax.float(raw) do
          {:ok, f} ->
            f

          {:error, type, msg} ->
            throw({:nested, [%{type: type, loc: ["expires_at"], msg: msg, input: raw}]})
        end
    end
  end

  defp bucket(credentials, collection, suffix) do
    case Object.get(credentials, collection) do
      %Object{pairs: pairs} ->
        Enum.reduce_while(pairs, nil, fn {key, entry}, fallback ->
          case cache_entry_value(entry) do
            nil ->
              {:cont, fallback}

            value ->
              if String.ends_with?(key, suffix),
                do: {:halt, value},
                else: {:cont, fallback || value}
          end
        end)

      _ ->
        nil
    end
  end

  defp cache_entry_value(%Object{} = entry) do
    case Object.get(entry, "value") do
      %Object{} = value -> value
      _ -> entry
    end
  end

  defp cache_entry_value(_), do: nil
end
