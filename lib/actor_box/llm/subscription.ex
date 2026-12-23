defmodule ActorBox.LLM.Subscription do
  @moduledoc """
  The ChatGPT subscription login as the Python server keeps it
  (`openhands/sdk/llm/auth/credentials.py` and `openai.py`): OAuth
  credentials in `<profile dir>/auth/openai_oauth.json`, the folder created
  owner-only (0700) whenever the store is consulted, and a file that does
  not parse or validate deleted on read.

  What needs auth.openai.com is not ported: starting a device login,
  refreshing an expired login, and building the runtime LLM of a stored
  login. Those answer `{:error, {:deferred, what}}`.
  """

  alias ActorBox.{PyErrors, PyJSON}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.{Model, Store}

  @vendor "openai"

  defp credentials_dir do
    dir = Path.join(Store.default_dir(), "auth")
    File.mkdir_p(dir)
    File.chmod(dir, 0o700)
    dir
  end

  defp credentials_file, do: Path.join(credentials_dir(), "#{@vendor}_oauth.json")

  @doc """
  `CredentialStore.get("openai")`: `{:ok, %{expires_at: ms}}`, or `nil`
  when there is no valid login (a bad file is removed).
  """
  def credentials do
    path = credentials_file()

    with {:ok, bytes} <- File.read(path),
         {:ok, %Object{} = data} <- PyErrors.json_loads(bytes),
         {:ok, creds} <- validate(data) do
      creds
    else
      {:error, :enoent} ->
        nil

      _ ->
        File.rm(path)
        nil
    end
  end

  # OAuthCredentials: type "oauth", vendor, access_token, refresh_token
  # (strings), expires_at (an integer, in milliseconds).
  defp validate(data) do
    strings? =
      Enum.all?(~w(vendor access_token refresh_token), &is_binary(Object.get(data, &1)))

    type_ok? = Object.get(data, "type", "oauth") == "oauth"

    case ActorBox.Lax.int(Object.get(data, "expires_at")) do
      {:ok, expires_at} when strings? and type_ok? -> {:ok, %{expires_at: expires_at}}
      _ -> :error
    end
  end

  defp expired?(%{expires_at: at}), do: at < System.os_time(:millisecond) + 60_000

  @doc "`GET /api/llm/subscription/openai/status`."
  def status do
    case credentials() do
      nil ->
        {:json, 200, status_body(false, nil)}

      creds ->
        if expired?(creds),
          do: deferred_refresh(),
          else: {:json, 200, status_body(true, creds.expires_at)}
    end
  end

  defp deferred_refresh,
    do: deferred("refreshing an expired ChatGPT subscription login (needs auth.openai.com)")

  @doc "`POST /api/llm/subscription/openai/logout`."
  def logout do
    File.rm(credentials_file())
    {:json, 200, status_body(false, nil)}
  end

  @doc "`POST /api/llm/subscription/openai/device/start`: needs auth.openai.com."
  def device_start,
    do: deferred("starting a ChatGPT device login (needs auth.openai.com)")

  @doc """
  `POST /api/llm/subscription/openai/device/poll`. No device login is ever
  pending here (starting one is not ported), so a valid body is 404.
  """
  def device_poll(_request),
    do: {:json, 404, %{detail: "Subscription device login not found or expired"}}

  @doc "`GET /api/llm/subscription/openai/models`."
  def models,
    do: {:json, 200, PyJSON.object(vendor: @vendor, models: ActorBox.LLM.Catalog.codex_models())}

  defp status_body(connected, expires_at),
    do:
      PyJSON.object(
        vendor: @vendor,
        connected: connected,
        account_email: nil,
        expires_at: expires_at
      )

  @doc """
  `create_subscription_llm_from_config`: the vendor must be `openai` and a
  login must be stored. Building the runtime LLM from a stored login is not
  ported.
  """
  def runtime_llm(llm) do
    vendor = Model.get(llm, "subscription_vendor")
    vendor = if ActorBox.Settings.Validators.truthy?(vendor), do: vendor, else: @vendor

    cond do
      vendor != @vendor ->
        {:error, {:value_error, "Unsupported subscription vendor: #{vendor}"}}

      true ->
        case credentials() do
          nil ->
            {:error, {:value_error, "OpenAI subscription login is required"}}

          _creds ->
            {:error, {:deferred, "an LLM that runs on a ChatGPT subscription login"}}
        end
    end
  end

  defp deferred(what),
    do: {:json, 501, %{detail: "Not implemented in actor-box yet: #{what}"}}
end
