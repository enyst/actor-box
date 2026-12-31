defmodule ActorBox.InternalCredential do
  @moduledoc """
  The credential this server uses to call its own API, as the SDK's
  `internal_credential.py`: a random value drawn once per process and kept
  only in memory, never in the environment, so commands an agent runs
  cannot inherit it. In-process callers (the project tools) present it in
  `X-Session-API-Key`; `ActorBox.Auth` accepts it wherever a session key is,
  as an `:internal` principal.
  """

  @key {__MODULE__, :value}

  @doc "Draw the credential (at application start)."
  def boot do
    # token_urlsafe(32)
    value = 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
    :persistent_term.put(@key, value)
  end

  @doc "The credential."
  def value, do: :persistent_term.get(@key)

  @doc "The header that carries it."
  def headers, do: [{"x-session-api-key", value()}]

  @doc "Whether `candidate` is the credential (compared in constant time)."
  def internal?(candidate) when is_binary(candidate) and candidate != "",
    do: Plug.Crypto.secure_compare(candidate, value())

  def internal?(_), do: false
end
