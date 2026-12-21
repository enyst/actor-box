defmodule ActorBox.Init do
  @moduledoc """
  Deferred init (warm-pool dormant mode), as `init_router.py` does it.

  A server booted with `deferred_init` is *dormant*: the status routes
  answer, but `ActorBox.Contract.gated?/1` routes get 503 until `POST
  /api/init` delivers the per-user configuration. `initialize/1` moves
  dormant -> initializing -> ready; an attempt that fails puts back the
  environment it changed, records the error and returns to dormant so the
  orchestrator can retry. The state lives in memory only: a restarted
  server is dormant again.

  One deliberate difference: Python never hands delivered
  `allow_cors_origins` to its CORS middleware (built at boot); actor-box
  reads the running configuration on every request, so they take effect.
  """

  use GenServer
  require Logger

  alias ActorBox.Config

  @status {__MODULE__, :status}
  @session_key_env "OH_SESSION_API_KEYS_0"
  @default_conversations_path "workspace/conversations"

  @doc "Set the boot state: dormant when `config.deferred_init`, otherwise not deferred."
  def boot(%Config{deferred_init: true}) do
    :persistent_term.put(@status, %{state: "dormant", error: nil})
    Logger.info("Server started in deferred-init mode; awaiting POST /api/init")
  end

  def boot(%Config{}), do: :persistent_term.put(@status, nil)

  @doc "`%{state: ..., error: ...}`, or nil on a server that was not booted deferred."
  def status, do: :persistent_term.get(@status, nil)

  @doc "Whether requests to gated routes may pass: not deferred, or ready."
  def open? do
    case status() do
      nil -> true
      %{state: state} -> state == "ready"
    end
  end

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil), do: {:ok, nil}

  @doc """
  Initialize from a validated `InitRequest` (a map of the fields given).
  Returns `{:ok, status}` or `{:error, http_status, detail}`.
  """
  def initialize(request) do
    base = Config.current()

    with :ok <- GenServer.call(__MODULE__, {:begin, request, base}) do
      new_config = build_config(base, request)

      case prepare(new_config, request) do
        :ok ->
          Config.put(new_config)
          GenServer.call(__MODULE__, :commit)
          Logger.info("deferred_init: server transitioned to ready")
          {:ok, status()}

        {:error, error} ->
          Logger.error("deferred_init: /api/init failed; rolling back to dormant: #{error}")
          GenServer.call(__MODULE__, {:fail, error})
          {:error, 500, error}
      end
    end
  end

  @impl true
  def handle_call({:begin, request, base}, _from, state) do
    reply =
      cond do
        status().state != "dormant" ->
          {:error, 400, "server already in state: #{status().state}"}

        Enum.any?(request["session_api_keys"] || [], &(&1 == "")) ->
          {:error, 422, "session_api_keys cannot contain empty keys"}

        refusal = Config.member_mode_refusal(build_config(base, request)) ->
          {:error, 422, refusal}

        true ->
          :persistent_term.put(@status, %{state: "initializing", error: nil})
          :ok
      end

    {:reply, reply, state}
  end

  def handle_call(:commit, _from, state) do
    :persistent_term.put(@status, %{state: "ready", error: nil})
    {:reply, :ok, state}
  end

  def handle_call({:fail, error}, _from, state) do
    :persistent_term.put(@status, %{state: "dormant", error: error})
    {:reply, :ok, state}
  end

  # The dormant configuration with the delivered fields over it
  # (`_build_initialized_config`). Fields actor-box does not use yet are kept
  # in `extra` for the services that will.
  defp build_config(base, request) do
    config = %{base | deferred_init: false}
    keys = request["session_api_keys"]
    secret = request["secret_key"]

    config = if keys != nil, do: %{config | session_api_keys: keys}, else: config

    config =
      cond do
        is_binary(secret) and String.trim(secret) != "" -> %{config | secret_key: secret}
        keys not in [nil, []] and base.secret_key == nil -> %{config | secret_key: hd(keys)}
        true -> config
      end

    config =
      Enum.reduce(
        [
          previous_secret_keys: "previous_secret_keys",
          web_url: "web_url",
          allow_cors_origins: "allow_cors_origins"
        ],
        config,
        fn {field, key}, acc ->
          if request[key] != nil, do: Map.put(acc, field, request[key]), else: acc
        end
      )

    delivered =
      for key <-
            ~w(conversations_path bash_events_dir conversation_worktree_root webhooks max_concurrent_runs telemetry),
          request[key] != nil,
          into: %{},
          do: {key, request[key]}

    %{config | extra: Map.merge(config.extra, delivered)}
  end

  # The steps that can fail, undone if one does. Python enters its
  # conversation service here, which creates the conversations directory.
  defp prepare(config, request) do
    env = request["env"] || %{}
    previous = Map.new([@session_key_env | Map.keys(env)], &{&1, System.get_env(&1)})
    System.put_env(env)

    if config.session_api_keys != [],
      do: System.put_env(@session_key_env, hd(config.session_api_keys))

    path = config.extra["conversations_path"] || @default_conversations_path

    case File.mkdir_p(path) do
      :ok ->
        :ok

      {:error, reason} ->
        restore_env(previous)
        {:error, python_os_error(reason, path)}
    end
  end

  defp restore_env(previous) do
    Enum.each(previous, fn
      {key, nil} -> System.delete_env(key)
      {key, value} -> System.put_env(key, value)
    end)
  end

  @os_errors %{
    enoent: {"FileNotFoundError", 2, "No such file or directory"},
    eacces: {"PermissionError", 13, "Permission denied"},
    eperm: {"PermissionError", 1, "Operation not permitted"},
    eexist: {"FileExistsError", 17, "File exists"},
    enotdir: {"NotADirectoryError", 20, "Not a directory"},
    erofs: {"OSError", 30, "Read-only file system"},
    enospc: {"OSError", 28, "No space left on device"}
  }

  # `f"{type(exc).__name__}: {exc}"` for the OSError Python's mkdir raises.
  defp python_os_error(reason, path) do
    {type, errno, text} = Map.get(@os_errors, reason, {"OSError", 5, "Input/output error"})
    "#{type}: [Errno #{errno}] #{text}: '#{path}'"
  end
end
