defmodule ActorBox.JWTTest do
  use ExUnit.Case, async: true
  alias ActorBox.JWT

  @fixture "test/fixtures/jwt_joserfc.json" |> File.read!() |> JSON.decode!()

  defp keys(format) do
    for {name, key} <- [es: @fixture["keys"]["es"], ed: @fixture["keys"]["ed"]] do
      material = if format == :pem, do: key["public_pem"], else: key["public_jwk"]
      _ = name

      %{
        kid: key["kid"],
        key: JWT.load_public_key!(material),
        issuer: "https://canvas.test",
        audience: "agent-server",
        scopes: ["api", "api:read"]
      }
    end
  end

  defp verify(token, format),
    do:
      JWT.verify(token, keys(format),
        now: @fixture["now"],
        leeway_seconds: 30,
        max_lifetime_seconds: 3600
      )

  for format <- [:pem, :jwk], {name, _} <- @fixture["tokens"] do
    test "#{name} (#{format} keys) gets the Python server's verdict" do
      expected = @fixture["python_verdicts"][unquote(name)]

      case verify(@fixture["tokens"][unquote(name)], unquote(format)) do
        {:ok, verified} ->
          assert expected, "Python rejects this token"
          assert verified.kid == expected["kid"]
          assert verified.subject == expected["subject"]
          assert verified.name == expected["name"]
          assert Enum.sort(verified.scopes) == expected["scopes"]

        :error ->
          assert expected == nil, "Python accepts this token"
      end
    end
  end

  test "private keys and other curves are refused" do
    assert_raise ArgumentError, ~r/private/, fn ->
      JWT.load_public_key!(@fixture["keys"]["es_private_jwk"])
    end

    {public, _} = :crypto.generate_key(:ecdh, :secp256r1)

    p256 =
      :public_key.pem_encode([
        :public_key.pem_entry_encode(
          :SubjectPublicKeyInfo,
          {{:ECPoint, public}, {:namedCurve, {1, 2, 840, 10045, 3, 1, 7}}}
        )
      ])

    assert_raise ArgumentError, ~r/P-384/, fn -> JWT.load_public_key!(p256) end
  end

  test "an HMAC or none token never verifies, even naming a configured kid" do
    header = Base.url_encode64(~s({"alg":"none","kid":"es-1"}), padding: false)

    claims =
      Base.url_encode64(
        ~s({"iss":"https://canvas.test","aud":"agent-server","scope":"api","nbf":1,"exp":9999999999}),
        padding: false
      )

    assert verify(header <> "." <> claims <> ".", :pem) == :error

    hs = Base.url_encode64(~s({"alg":"HS256","kid":"es-1"}), padding: false)
    input = hs <> "." <> claims

    mac =
      :crypto.mac(:hmac, :sha256, @fixture["keys"]["es"]["public_pem"], input)
      |> Base.url_encode64(padding: false)

    assert verify(input <> "." <> mac, :pem) == :error
  end

  test "garbage is refused" do
    for token <- ["", "a.b", "a.b.c", "....", String.duplicate("x", 50)] do
      assert verify(token, :pem) == :error
    end
  end
end
