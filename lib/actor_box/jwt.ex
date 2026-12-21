defmodule ActorBox.JWT do
  @moduledoc """
  Verification of signed bearer tokens against configured public keys, with
  the Python server's rules (`jwt_auth.py`, joserfc underneath), using only
  OTP's `:crypto` and `:public_key`.

  ES384 (P-384) and EdDSA (Ed25519, Ed448) only. `none` and every HMAC
  algorithm are refused, so a public key can never act as a shared secret.

  Fails closed: an unknown or missing `kid`, an algorithm that does not fit
  the key, a bad signature, a missing or mismatched `iss` or `aud`, a missing
  `exp` or `nbf`, an expired or not-yet-valid token, a lifetime over the
  maximum and a scope the key does not permit all reject the token.
  """

  @p384 {1, 3, 132, 0, 34}
  @ed25519 {1, 3, 101, 112}
  @ed448 {1, 3, 101, 113}

  # joserfc's JWS header registry. Unknown header names are refused, as there.
  # `crit` and `b64` are refused too: no extension is supported, and the
  # Python server's issuer never sends them.
  @allowed_headers ~w(alg jku jwk kid x5u x5c x5t x5t#S256 typ cty)

  defmodule Verified do
    @moduledoc "A token that passed verification."
    defstruct [:kid, :issuer, :subject, :scopes, :expires_at, :name]
  end

  @doc """
  Parse a PEM public key or a single JWK (a JSON object). Raises for private
  keys and for any key that is not P-384 or EdDSA.
  """
  def load_public_key!(material) when is_binary(material) do
    text = String.trim(material)
    if String.starts_with?(text, "{"), do: from_jwk!(JSON.decode!(text)), else: from_pem!(text)
  end

  def load_public_key!(_), do: raise(ArgumentError, "auth public key is required")

  defp from_jwk!(%{"d" => _}),
    do: raise(ArgumentError, "auth public key must not contain private key material")

  defp from_jwk!(%{"kty" => "EC", "crv" => "P-384", "x" => x, "y" => y}) do
    {x, y} = {b64!(x), b64!(y)}

    if byte_size(x) != 48 or byte_size(y) != 48,
      do: raise(ArgumentError, "invalid P-384 public key")

    {:ec, <<4, x::binary, y::binary>>}
  end

  defp from_jwk!(%{"kty" => "EC"}), do: raise(ArgumentError, "EC public key must use curve P-384")

  defp from_jwk!(%{"kty" => "OKP", "crv" => crv, "x" => x}) when crv in ["Ed25519", "Ed448"],
    do: {:eddsa, okp_curve(crv), b64!(x)}

  defp from_jwk!(_), do: raise(ArgumentError, "public key must be an EC P-384 or EdDSA key")

  defp from_pem!(pem) do
    case :public_key.pem_decode(pem) do
      [{:SubjectPublicKeyInfo, _, _} = entry] ->
        case :public_key.pem_entry_decode(entry) do
          {{:ECPoint, point}, {:namedCurve, @p384}} -> {:ec, point}
          {{:ECPoint, point}, {:namedCurve, @ed25519}} -> {:eddsa, :ed25519, point}
          {{:ECPoint, point}, {:namedCurve, @ed448}} -> {:eddsa, :ed448, point}
          {{:ECPoint, _}, _} -> raise ArgumentError, "EC public key must use curve P-384"
          _ -> raise ArgumentError, "public key must be an EC P-384 or EdDSA key"
        end

      [{type, _, _}] when type in [:ECPrivateKey, :PrivateKeyInfo, :RSAPrivateKey] ->
        raise ArgumentError, "auth public key must not contain private key material"

      _ ->
        raise ArgumentError, "public key must be an EC P-384 or EdDSA key"
    end
  end

  defp okp_curve("Ed25519"), do: :ed25519
  defp okp_curve("Ed448"), do: :ed448

  @doc """
  Verify `token` against the configured `keys` (see `ActorBox.Config`).
  Returns `{:ok, %Verified{}}` or `:error`.
  """
  def verify(token, keys, opts) when is_binary(token) do
    now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:second) end)
    leeway = Keyword.fetch!(opts, :leeway_seconds)
    max_lifetime = Keyword.fetch!(opts, :max_lifetime_seconds)

    with [h64, p64, s64] <- String.split(token, "."),
         {:ok, header} <- decode_json(h64),
         true <- Enum.all?(Map.keys(header), &(&1 in @allowed_headers)),
         kid when is_binary(kid) <- header["kid"],
         %{} = configured <- Enum.find(keys, &(&1.kid == kid)),
         {:ok, signature} <- b64(s64),
         true <- signature_valid?(configured.key, header["alg"], h64 <> "." <> p64, signature),
         {:ok, claims} <- decode_json(p64),
         :ok <- validate_claims(claims, configured, now, leeway),
         true <- claims["exp"] - claims["nbf"] <= max_lifetime,
         {:ok, scopes} <- permitted_scopes(claims["scope"], configured.scopes) do
      {:ok,
       %Verified{
         kid: kid,
         issuer: configured.issuer,
         subject: string_or_nil(claims["sub"]),
         scopes: scopes,
         expires_at: claims["exp"],
         name: string_or_nil(claims["name"])
       }}
    else
      _ -> :error
    end
  end

  def verify(_token, _keys, _opts), do: :error

  defp signature_valid?(
         {:ec, point},
         "ES384",
         input,
         <<r::unsigned-big-384, s::unsigned-big-384>>
       ) do
    der = :public_key.der_encode(:"ECDSA-Sig-Value", {:"ECDSA-Sig-Value", r, s})
    :crypto.verify(:ecdsa, :sha384, input, der, [point, :secp384r1])
  end

  defp signature_valid?({:eddsa, curve, public}, "EdDSA", input, signature),
    do: :crypto.verify(:eddsa, :none, input, signature, [public, curve])

  defp signature_valid?(_key, _alg, _input, _signature), do: false

  defp validate_claims(claims, configured, now, leeway) do
    checks = [
      essential: Enum.all?(~w(iss aud exp nbf), &(claims[&1] != nil)),
      iss: claims["iss"] == configured.issuer,
      aud: audience_matches?(claims["aud"], configured.audience),
      exp: numeric?(claims["exp"]) and claims["exp"] > now - leeway,
      nbf: numeric?(claims["nbf"]) and claims["nbf"] <= now + leeway,
      iat:
        not Map.has_key?(claims, "iat") or
          (numeric?(claims["iat"]) and claims["iat"] <= now + leeway),
      sub: not Map.has_key?(claims, "sub") or is_binary(claims["sub"]),
      jti: not Map.has_key?(claims, "jti") or is_binary(claims["jti"])
    ]

    if Enum.all?(checks, fn {_, ok} -> ok end), do: :ok, else: :error
  end

  defp audience_matches?(aud, expected) when is_binary(aud), do: aud == expected

  defp audience_matches?(aud, expected) when is_list(aud) and aud != [],
    do: Enum.all?(aud, &is_binary/1) and expected in aud

  defp audience_matches?(_, _), do: false

  defp permitted_scopes(scope, allowed) when is_binary(scope) do
    scopes = scope |> String.split() |> MapSet.new()

    if MapSet.size(scopes) > 0 and MapSet.subset?(scopes, MapSet.new(allowed)),
      do: {:ok, scopes},
      else: :error
  end

  defp permitted_scopes(_, _), do: :error

  defp numeric?(value), do: is_integer(value) or is_float(value)

  defp decode_json(segment) do
    with {:ok, raw} <- b64(segment),
         {:ok, %{} = map} <- JSON.decode(raw) do
      {:ok, map}
    else
      _ -> :error
    end
  end

  defp b64(segment), do: Base.url_decode64(segment, padding: false)

  defp b64!(segment) do
    case b64(segment) do
      {:ok, bytes} -> bytes
      :error -> raise ArgumentError, "invalid base64url in JWK"
    end
  end

  defp string_or_nil(value) when is_binary(value), do: value
  defp string_or_nil(_), do: nil
end
