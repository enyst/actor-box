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

  alias ActorBox.{Config, JWT, PyJSON}

  defmodule Principal do
    @moduledoc """
    Who a request was authenticated as. `role` is `:write` for keys, `api`
    tokens and anonymous callers; only a token carrying `api:read` alone
    reads. `expires_at` is a token's `exp`, nil for keys. `on_behalf_of`
    is the outside person an agent says the request is for
    (`{id, name}`, from `X-OpenHands-On-Behalf-Of`).
    """
    defstruct kind: :anonymous,
              subject: nil,
              name: nil,
              role: :write,
              expires_at: nil,
              on_behalf_of: nil
  end

  @on_behalf_of "x-openhands-on-behalf-of"
  # An outside person's id names their platform (slack:U123), so it can
  # never be a member's or a conversation's.
  @outside_person ~r/\A(?!member:|conversation:)[a-z0-9]+:\S{1,200}\z/u

  @doc "Whether `principal` is an agent (a subject under `member:agent:`)."
  def agent?(%Principal{subject: subject}),
    do: is_binary(subject) and String.starts_with?(subject, "member:agent:")

  @doc """
  `Principal.author`: who messages this caller sends show (a
  `MessageAuthor` object), the outside person first; nil for keys.
  """
  def author(%Principal{on_behalf_of: {id, name}}), do: PyJSON.object(id: id, name: name)
  def author(%Principal{subject: nil}), do: nil
  # MessageAuthor as saved: a name that is None is left out.
  def author(%Principal{subject: subject, name: nil}), do: PyJSON.object(id: subject)
  def author(%Principal{subject: subject, name: name}), do: PyJSON.object(id: subject, name: name)

  @doc """
  `access.with_on_behalf_of`: `principal` with the outside person the
  request's `X-OpenHands-On-Behalf-Of` names (URL-encoded,
  `id=slack%3AU123&name=Dana`). `{:ok, principal}`, `{:error, :forbidden,
  detail}` when the caller is not an agent, or `{:error, :unprocessable,
  detail}`.
  """
  def with_on_behalf_of(%Principal{} = principal, headers) do
    case List.keyfind(headers, @on_behalf_of, 0) do
      nil ->
        {:ok, principal}

      {_, value} ->
        if agent?(principal) do
          fields = parse_qsl(value)
          id = Map.get(fields, "id", "")
          name = fields |> Map.get("name", "") |> String.trim()

          if Regex.match?(@outside_person, id) and length(String.to_charlist(name)) in 1..200,
            do: {:ok, %{principal | on_behalf_of: {id, name}}},
            else:
              {:error, :unprocessable,
               "X-OpenHands-On-Behalf-Of needs an id such as slack:U123 and a name"}
        else
          {:error, :forbidden, "Only an agent may post on someone's behalf"}
        end
    end
  end

  # dict(urllib.parse.parse_qsl(value)): pairs split on "&", blank values
  # dropped, "+" a space, %XX decoded (an invalid escape kept as is, bytes
  # decoded as UTF-8 with U+FFFD for invalid ones), the last value winning.
  defp parse_qsl(value) do
    value
    |> String.split("&")
    |> Enum.reduce(%{}, fn pair, acc ->
      case String.split(pair, "=", parts: 2) do
        [key, v] when v != "" -> Map.put(acc, unquote_plus(key), unquote_plus(v))
        _ -> acc
      end
    end)
  end

  defp unquote_plus(text) do
    text
    |> String.replace("+", " ")
    |> unquote_bytes(<<>>)
    |> String.replace_invalid()
  end

  defp unquote_bytes(<<"%", a, b, rest::binary>>, acc)
       when a in ?0..?9 or a in ?a..?f or a in ?A..?F do
    if b in ?0..?9 or b in ?a..?f or b in ?A..?F,
      do: unquote_bytes(rest, <<acc::binary, String.to_integer(<<a, b>>, 16)>>),
      else: unquote_bytes(<<a, b, rest::binary>>, <<acc::binary, "%">>)
  end

  defp unquote_bytes(<<c, rest::binary>>, acc), do: unquote_bytes(rest, <<acc::binary, c>>)
  defp unquote_bytes(<<>>, acc), do: acc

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
      # The process's own credential, accepted wherever a session key is.
      Enum.any?(keys, &ActorBox.InternalCredential.internal?/1) ->
        {:ok, %Principal{kind: :internal}}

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
