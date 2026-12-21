defmodule ActorBox.Auth do
  @moduledoc """
  The single place that decides who a request is, as `auth.py` does in the
  Python server.

  Credentials:

    * a session key, from the sources each entry point accepts (the
      `X-Session-API-Key` header on `/api`, a socket's first frame, the
      deprecated socket query parameter and header). A key is never read
      from `Authorization: Bearer`;
    * a signed token (`ActorBox.JWT`) in `Authorization: Bearer` or a
      socket's first frame, when issuer keys are configured.

  With no key and no issuer key configured, everyone is anonymous and
  allowed, which the server only permits on loopback (`mix actor_box.serve`).
  """

  alias ActorBox.{Config, JWT}

  defmodule Principal do
    @moduledoc """
    Who a request was authenticated as. `role` is `:write` for keys, `api`
    tokens and anonymous callers; only a token carrying `api:read` alone
    reads. `expires_at` is a token's `exp`, nil for keys.
    """
    defstruct kind: :anonymous, subject: nil, name: nil, role: :write, expires_at: nil
  end

  @doc "Whether any credential is required."
  def enabled?(%Config{} = config),
    do: config.session_api_keys != [] or config.auth_public_keys != []

  @doc """
  Authenticate. `keys` holds every session-key value presented in a source
  the entry point accepts; `bearer` is a token, if any. With
  `allow_read: true` an `api:read` token is accepted as a reader; only
  callers that then check each action's role pass it.

  Returns `{:ok, %Principal{}}` or `:error`.
  """
  def authenticate(%Config{} = config, keys, bearer \\ nil, opts \\ []) do
    scope = Keyword.get(opts, :scope, "api")
    allow_read = Keyword.get(opts, :allow_read, false)

    cond do
      not enabled?(config) ->
        {:ok, %Principal{}}

      token_principal = bearer && token_principal(config, bearer, scope, allow_read) ->
        {:ok, token_principal}

      Enum.any?(keys, &valid_key?(config, &1)) ->
        {:ok, %Principal{kind: :session_api_key}}

      true ->
        :error
    end
  end

  defp token_principal(%Config{auth_public_keys: []}, _bearer, _scope, _allow_read), do: nil

  defp token_principal(config, bearer, scope, allow_read) do
    case JWT.verify(bearer, config.auth_public_keys,
           max_lifetime_seconds: config.auth_token_max_lifetime_seconds,
           leeway_seconds: config.auth_token_leeway_seconds
         ) do
      {:ok, token} ->
        role =
          cond do
            MapSet.member?(token.scopes, scope) -> :write
            allow_read and scope == "api" and MapSet.member?(token.scopes, "api:read") -> :read
            true -> nil
          end

        role &&
          %Principal{
            kind: :jwt,
            subject: token.subject,
            name: token.name,
            role: role,
            expires_at: token.expires_at
          }

      :error ->
        nil
    end
  end

  defp valid_key?(config, candidate) when is_binary(candidate) and candidate != "" do
    Enum.reduce(config.session_api_keys, false, fn key, found ->
      Plug.Crypto.secure_compare(key, candidate) or found
    end)
  end

  defp valid_key?(_config, _candidate), do: false

  @doc "The token in `Authorization: Bearer <token>`, or nil."
  def bearer_token(conn) do
    case Plug.Conn.get_req_header(conn, "authorization") do
      [value | _] ->
        case String.split(value, " ", parts: 2) do
          [scheme, token] -> if String.downcase(scheme) == "bearer", do: String.trim(token)
          _ -> nil
        end

      [] ->
        nil
    end
  end
end
