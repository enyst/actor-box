defmodule Mix.Tasks.ActorBox.Serve do
  @shortdoc "Start the agent server"
  @moduledoc """
  Start the server, with the Python server's command line and bind rules:

      mix actor_box.serve [--host HOST] [--port PORT]

    * `--port` defaults to 8000.
    * Without `--host`, the server binds `127.0.0.1` when no credential is
      configured and `0.0.0.0` when one is.
    * Without a credential (a session key or an issuer key), a non-loopback
      host is refused unless `OH_AUTH_DISABLED=true`.
    * With member sign-in (issuer keys for `api` or `api:read`), a session key
      is refused, and so is a missing `OH_SECRET_KEY`.
  """
  use Mix.Task

  @impl true
  def run(args) do
    {opts, _rest, invalid} = OptionParser.parse(args, strict: [host: :string, port: :integer])
    if invalid != [], do: Mix.raise("unknown options: #{inspect(invalid)}")

    config = ActorBox.Config.load()
    credentials? = ActorBox.Auth.enabled?(config)
    host = opts[:host] || if(credentials?, do: "0.0.0.0", else: "127.0.0.1")
    ip = parse_ip!(host)

    cond do
      credentials? ->
        :ok

      config.auth_disabled ->
        Mix.shell().info(
          "OH_AUTH_DISABLED is set and no credential is configured: the agent server on #{host} is unauthenticated."
        )

      not loopback?(ip) ->
        Mix.raise(
          "Refusing to start on #{host} without a credential: the agent server would be " <>
            "unauthenticated and reachable from the network. Set SESSION_API_KEY (or " <>
            "OH_SESSION_API_KEYS_0), bind to a loopback address with --host, or set " <>
            "OH_AUTH_DISABLED=true to run unauthenticated deliberately."
        )

      true ->
        :ok
    end

    if refusal = member_mode_refusal(config), do: Mix.raise(refusal)

    port = opts[:port] || 8000
    Application.put_env(:actor_box, :listen, {ip, port})
    Mix.shell().info("Starting actor-box (OpenHands Agent Server API) on #{host}:#{port}")
    Mix.Task.run("app.start")
    Process.sleep(:infinity)
  end

  # Member sign-in (issuer keys trusted for api or api:read) has no shared
  # key, and then the secret key has no fallback, so it must be set.
  defp member_mode_refusal(config) do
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

  defp parse_ip!(host) do
    case host
         |> String.trim_leading("[")
         |> String.trim_trailing("]")
         |> String.to_charlist()
         |> :inet.parse_address() do
      {:ok, ip} ->
        ip

      {:error, _} ->
        if host == "localhost", do: {127, 0, 0, 1}, else: Mix.raise("invalid --host: #{host}")
    end
  end

  defp loopback?({127, _, _, _}), do: true
  defp loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp loopback?(_), do: false
end
