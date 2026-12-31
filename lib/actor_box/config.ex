defmodule ActorBox.Config do
  @moduledoc """
  Server configuration, loaded like the Python server's `load_config/1`:
  a JSON file (`OPENHANDS_AGENT_SERVER_CONFIG_PATH`, default
  `workspace/openhands_agent_server_config.json`), with `OH_*` environment
  variables merged over it.

  Only the fields actor-box uses so far are typed here. The rest of the file
  is kept in `:extra`, untouched, for later phases.
  """

  alias ActorBox.Config.Env

  @default_path "workspace/openhands_agent_server_config.json"
  @default_scopes ["api", "api:read"]

  @public_key_fields [
    kid: :string,
    public_key: :string,
    issuer: :string,
    audience: :string,
    scopes: {:list, :string}
  ]

  @schema [
    session_api_keys: {:list, :string},
    auth_public_keys: {:list, {:model, @public_key_fields}},
    auth_token_max_lifetime_seconds: :integer,
    auth_token_leeway_seconds: :integer,
    auth_disabled: :boolean,
    allow_cors_origins: {:list, :string},
    allow_cors_origin_regex: {:optional, :string},
    secret_key: {:optional, :string},
    previous_secret_keys: {:list, :string},
    deferred_init: :boolean,
    web_url: {:optional, :string}
  ]

  # Untyped fields actor-box already uses, read from the environment as the
  # Python server reads them (a `Path` is a plain string there). They stay
  # in `:extra`.
  @env_extra [
    conversations_path: :string,
    bash_events_dir: :string,
    conversation_worktree_root: :string,
    workspace_root: :string,
    workspace_path: :string,
    static_files_path: {:optional, :string},
    enable_browser: :boolean,
    enable_vscode: :boolean,
    vscode_port: :integer,
    vscode_base_path: {:optional, :string},
    lease_ttl_seconds: :float,
    max_concurrent_runs: :integer,
    conversation_idle_ttl_seconds: {:optional, :float},
    # MarketplaceRegistration items; `auto_load` (bool or names) comes from JSON.
    registered_marketplaces: {:list, {:model, [name: :string, source: :string]}}
  ]

  @path_fields [
    :conversations_path,
    :bash_events_dir,
    :conversation_worktree_root,
    :workspace_root,
    :workspace_path,
    :static_files_path
  ]

  defstruct session_api_keys: [],
            auth_public_keys: [],
            auth_token_max_lifetime_seconds: 3600,
            auth_token_leeway_seconds: 30,
            auth_disabled: false,
            allow_cors_origins: [],
            allow_cors_origin_regex: nil,
            secret_key: nil,
            previous_secret_keys: [],
            deferred_init: false,
            web_url: nil,
            secret_key_was_blank: false,
            extra: %{}

  @type t :: %__MODULE__{}

  @doc "The running server's configuration."
  @spec current() :: t
  def current, do: :persistent_term.get(__MODULE__)

  @doc """
  The root path from `web_url`'s path (`OH_WEB_URL`), without a trailing
  slash, or "". Requests are served both under it and without it.
  """
  def root_path(%__MODULE__{web_url: nil}), do: ""

  def root_path(%__MODULE__{web_url: url}),
    do: String.trim_trailing(URI.parse(url).path || "", "/")

  @doc """
  Why `config` must not serve, or nil (`member_mode_refusal`): member
  sign-in (issuer keys trusted for `api` or `api:read`) has no shared key,
  and then the secret key has no fallback, so it must be set. Checked at
  startup and by `POST /api/init`.
  """
  def member_mode_refusal(%__MODULE__{} = config) do
    members? =
      Enum.any?(
        config.auth_public_keys,
        &Enum.any?(&1.scopes, fn s -> s in ["api", "api:read"] end)
      )

    cond do
      config.deferred_init or not members? ->
        nil

      config.session_api_keys != [] ->
        "Refusing to start with a session key while member tokens are trusted: member " <>
          "sign-in has no shared key (people sign in, agents use keys). Remove " <>
          "SESSION_API_KEY and OH_SESSION_API_KEYS_*."

      config.secret_key in [nil, ""] ->
        "Refusing to start without OH_SECRET_KEY while member tokens are trusted: saved " <>
          "secrets would not be encrypted. Set OH_SECRET_KEY (to the old session key's " <>
          "value, if one encrypted them before)."

      true ->
        nil
    end
  end

  @doc "Install `config` as the running server's configuration."
  def put(%__MODULE__{} = config), do: :persistent_term.put(__MODULE__, config)

  @doc """
  Load from a config file path and an environment map. Raises on an invalid
  value, so a misconfigured server never starts.
  """
  @spec load(%{optional(String.t()) => String.t()}, Path.t() | nil) :: t
  def load(env \\ System.get_env(), path \\ nil) do
    path = path || Map.get(env, "OPENHANDS_AGENT_SERVER_CONFIG_PATH", @default_path)
    file = read_file(path)
    from_env = Env.read({:model, @schema ++ @env_extra}, "OH", env)
    data = Env.merge(file, from_env, none_overrides: true)
    data = if data == :missing, do: %{}, else: data
    build(data, env)
  end

  defp read_file(path) do
    case File.read(path) do
      {:ok, text} ->
        case JSON.decode!(text) do
          %{} = data -> data
          _ -> raise ArgumentError, "config file must contain a JSON object: #{path}"
        end

      {:error, :enoent} ->
        %{}
    end
  end

  defp build(data, env) do
    known = Map.new(@schema, fn {name, _} -> {to_string(name), name} end)
    {typed, extra} = Map.split(data, Map.keys(known))
    defaults = %__MODULE__{}

    config =
      Enum.reduce(typed, defaults, fn {key, value}, acc ->
        field = Map.fetch!(known, key)
        Map.put(acc, field, cast!(field, value))
      end)

    config = %{
      config
      | extra: extra |> normalize_paths() |> normalize_run_limit() |> normalize_vscode()
    }

    config
    |> default_session_keys(typed, env)
    |> default_secret_key(env)
    |> validate!()
  end

  # pydantic validates these as `Path`, so "" becomes "." and "a//b/" "a/b".
  defp normalize_paths(extra) do
    # Only the `Path` fields: the others keep their text for their own
    # casts (`vscode_port: "47815/"` is not a port).
    Enum.reduce(@path_fields, extra, fn field, acc ->
      key = to_string(field)

      case acc do
        %{^key => path} when is_binary(path) ->
          Map.put(acc, key, ActorBox.Schema.normalize_path(path))

        _ ->
          acc
      end
    end)
  end

  # `max_concurrent_runs: int = Field(default=10, ge=1)`: lax ("1" is 1),
  # and an invalid value (0, null, "x") stops the server from starting.
  defp normalize_run_limit(%{"max_concurrent_runs" => v} = extra),
    do: Map.put(extra, "max_concurrent_runs", integer!(v, :max_concurrent_runs, &(&1 >= 1)))

  defp normalize_run_limit(extra), do: extra

  # `enable_vscode: bool = True`, `vscode_port: int = Field(8001, ge=1,
  # le=65535)`, `vscode_base_path: str | None`: lax as pydantic is, from
  # the environment or the JSON file alike; an invalid value stops the
  # server from starting.
  defp normalize_vscode(extra) do
    extra
    |> update_present("enable_vscode", &boolean!(&1, :enable_vscode))
    |> update_present("vscode_port", &integer!(&1, :vscode_port, fn n -> n in 1..65_535 end))
    |> update_present("vscode_base_path", fn
      nil -> nil
      path when is_binary(path) -> path
      other -> invalid!(:vscode_base_path, other)
    end)
  end

  defp update_present(map, key, fun) do
    case map do
      %{^key => value} -> Map.put(map, key, fun.(value))
      _ -> map
    end
  end

  # The legacy SESSION_API_KEY applies only when no session_api_keys are set.
  defp default_session_keys(config, typed, env) do
    keys =
      if Map.has_key?(typed, "session_api_keys"),
        do: config.session_api_keys,
        else: List.wrap(present(env["SESSION_API_KEY"]))

    %{config | session_api_keys: Enum.reject(keys, &(&1 == ""))}
  end

  # A blank or missing secret key falls back to the session key, as in Python.
  defp default_secret_key(config, env) do
    if blank?(config.secret_key) do
      fallback = present(env["SESSION_API_KEY"]) || present(env["OH_SESSION_API_KEYS_0"])
      was_blank = is_binary(config.secret_key)
      %{config | secret_key: fallback, secret_key_was_blank: was_blank}
    else
      config
    end
  end

  # Values are coerced as pydantic's lax mode does for the same field types,
  # so a config file the Python server accepts starts actor-box too.
  defp cast!(field, v)
       when field in [:session_api_keys, :allow_cors_origins, :previous_secret_keys],
       do: strings!(v, field)

  defp cast!(:auth_public_keys, v) when is_list(v), do: Enum.map(v, &public_key!/1)
  defp cast!(field, v) when field in [:auth_disabled, :deferred_init], do: boolean!(v, field)
  defp cast!(:auth_token_max_lifetime_seconds = f, v), do: integer!(v, f, &(&1 > 0))
  defp cast!(:auth_token_leeway_seconds = f, v), do: integer!(v, f, &(&1 >= 0))

  defp cast!(field, v)
       when field in [:allow_cors_origin_regex, :secret_key, :web_url] and
              (is_binary(v) or is_nil(v)),
       do: v

  defp cast!(field, v), do: invalid!(field, v)

  defp invalid!(field, v), do: raise(ArgumentError, "invalid #{field}: #{inspect(v)}")

  defp strings!(list, field) when is_list(list) do
    if Enum.all?(list, &is_binary/1), do: list, else: invalid!(field, list)
  end

  defp strings!(v, field), do: invalid!(field, v)

  # pydantic's lax coercions (`ActorBox.Lax`), so a config file the Python
  # server accepts starts actor-box too.
  defp boolean!(v, field) do
    case ActorBox.Lax.bool(v) do
      {:ok, bool} -> bool
      {:error, _, _} -> invalid!(field, v)
    end
  end

  defp integer!(v, field, valid?) do
    case ActorBox.Lax.int(v) do
      {:ok, int} -> if valid?.(int), do: int, else: invalid!(field, v)
      {:error, _, _} -> invalid!(field, v)
    end
  end

  defp public_key!(%{} = raw) do
    key = %{
      kid: nonempty!(raw["kid"], "kid"),
      public_key: raw["public_key"],
      issuer: nonempty!(raw["issuer"], "issuer"),
      audience: nonempty!(raw["audience"], "audience"),
      scopes: raw["scopes"] || @default_scopes
    }

    if key.scopes == [] or not Enum.all?(key.scopes, &single_token?/1),
      do: raise(ArgumentError, "scopes must be non-empty and contain no whitespace")

    Map.put(key, :key, ActorBox.JWT.load_public_key!(key.public_key))
  end

  defp public_key!(other), do: raise(ArgumentError, "invalid auth public key: #{inspect(other)}")

  defp validate!(config) do
    kids = Enum.map(config.auth_public_keys, & &1.kid)

    if length(kids) != length(Enum.uniq(kids)),
      do: raise(ArgumentError, "auth_public_keys must have unique kid values")

    if config.allow_cors_origin_regex, do: Regex.compile!(config.allow_cors_origin_regex)
    config
  end

  defp nonempty!(value, _name) when is_binary(value) and value != "", do: value
  defp nonempty!(_, name), do: raise(ArgumentError, "auth public key #{name} is required")

  defp single_token?(scope),
    do: is_binary(scope) and scope != "" and String.split(scope) == [scope]

  defp blank?(value), do: value == nil or String.trim(value) == ""
  defp present(value), do: if(value in [nil, ""], do: nil, else: value)
end
