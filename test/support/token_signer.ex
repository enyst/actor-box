defmodule ActorBox.Test.TokenSigner do
  @moduledoc "Signs ES384 tokens for tests, with a fresh P-384 key."

  def new_key(kid \\ "qa-kid") do
    {public, private} = :crypto.generate_key(:ecdh, :secp384r1)

    pem =
      :public_key.pem_encode([
        :public_key.pem_entry_encode(
          :SubjectPublicKeyInfo,
          {{:ECPoint, public}, {:namedCurve, {1, 3, 132, 0, 34}}}
        )
      ])

    %{kid: kid, private: private, pem: pem}
  end

  @doc "A key from a private P-384 JWK (a map or `PyJSON.Object` with `d`, `x`, `y`)."
  def from_jwk(%ActorBox.PyJSON.Object{pairs: pairs}, kid), do: from_jwk(Map.new(pairs), kid)

  def from_jwk(%{} = jwk, kid) do
    get = fn k -> Base.url_decode64!(Map.fetch!(jwk, k), padding: false) end
    public = <<4>> <> get.("x") <> get.("y")

    pem =
      :public_key.pem_encode([
        :public_key.pem_entry_encode(
          :SubjectPublicKeyInfo,
          {{:ECPoint, public}, {:namedCurve, {1, 3, 132, 0, 34}}}
        )
      ])

    %{kid: kid, private: get.("d"), pem: pem}
  end

  def config_entry(key, overrides \\ %{}) do
    Map.merge(
      %{
        "kid" => key.kid,
        "public_key" => key.pem,
        "issuer" => "https://canvas.test",
        "audience" => "agent-server"
      },
      overrides
    )
  end

  def sign(key, claims \\ %{}) do
    now = System.system_time(:second)

    claims =
      Map.merge(
        %{
          "iss" => "https://canvas.test",
          "aud" => "agent-server",
          "sub" => "github:1",
          "scope" => "api",
          "nbf" => now - 5,
          "exp" => now + 600
        },
        claims
      )

    header = b64(JSON.encode!(%{"alg" => "ES384", "kid" => key.kid}))
    input = header <> "." <> b64(JSON.encode!(claims))
    der = :crypto.sign(:ecdsa, :sha384, input, [key.private, :secp384r1])
    {:"ECDSA-Sig-Value", r, s} = :public_key.der_decode(:"ECDSA-Sig-Value", der)
    input <> "." <> b64(<<r::unsigned-big-384, s::unsigned-big-384>>)
  end

  defp b64(data), do: Base.url_encode64(data, padding: false)
end
