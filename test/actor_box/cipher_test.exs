defmodule ActorBox.CipherTest do
  # test/fixtures/cipher_sdk.json is recorded from the SDK's Cipher
  # (scripts/fixtures/gen_cipher.py).
  use ExUnit.Case, async: true

  alias ActorBox.Cipher

  @fixture "test/fixtures/cipher_sdk.json" |> File.read!() |> JSON.decode!()

  setup do
    %{
      current: Cipher.new(@fixture["key"]),
      both: Cipher.new(@fixture["key"], [@fixture["previous"]])
    }
  end

  test "decrypts the SDK's tokens under the current key", %{current: current, both: both} do
    for %{"key" => "current", "plaintext" => text, "token" => token} <- @fixture["cases"] do
      assert Cipher.decrypt(current, token) == {:ok, text}
      assert Cipher.decrypt(both, token) == {:ok, text}
      assert Cipher.current?(both, token)
    end
  end

  test "a previous key decrypts but is not current", %{current: current, both: both} do
    for %{"key" => "old", "plaintext" => text, "token" => token} <- @fixture["cases"] do
      assert Cipher.decrypt(current, token) == :error
      assert Cipher.decrypt(both, token) == {:ok, text}
      refute Cipher.current?(both, token)
      assert {:ok, rotated} = Cipher.rotate(both, token)
      assert Cipher.current?(both, rotated)
      # MultiFernet.rotate keeps the token's creation timestamp.
      assert timestamp(rotated) == timestamp(token)
      assert Cipher.decrypt(current, rotated) == {:ok, text}
    end
  end

  test "encrypts byte for byte as Fernet does from the same parts" do
    %{"plaintext" => text, "timestamp" => ts, "iv_byte" => b, "token" => token} =
      @fixture["fixed"]

    <<signing::binary-16, encryption::binary-16>> = :crypto.hash(:sha256, @fixture["key"])
    assert Cipher.encrypt_at({signing, encryption}, text, ts, :binary.copy(<<b>>, 16)) == token
  end

  test "round-trips its own tokens", %{current: current} do
    for text <- ["", "a", String.duplicate("b", 16), "é ✅"] do
      token = Cipher.encrypt(current, text)
      assert String.starts_with?(token, Cipher.token_prefix())
      assert Cipher.decrypt(current, token) == {:ok, text}
    end
  end

  test "nil passes through, as None does in the SDK", %{current: current} do
    assert Cipher.encrypt(current, nil) == nil
    assert Cipher.decrypt(current, nil) == {:ok, nil}
  end

  test "rotation keeps the timestamp of a fixed-parts token" do
    old = Cipher.new(@fixture["previous"])
    <<signing::binary-16, encryption::binary-16>> = :crypto.hash(:sha256, @fixture["previous"])
    token = Cipher.encrypt_at({signing, encryption}, "x", 1_700_000_000, :binary.copy(<<1>>, 16))
    assert Cipher.decrypt(old, token) == {:ok, "x"}
    both = Cipher.new(@fixture["key"], [@fixture["previous"]])
    assert {:ok, rotated} = Cipher.rotate(both, token)
    assert timestamp(rotated) == 1_700_000_000
    assert Cipher.decrypt(Cipher.new(@fixture["key"]), rotated) == {:ok, "x"}
  end

  defp timestamp(token) do
    <<0x80, ts::unsigned-big-64, _::binary>> = Base.url_decode64!(token)
    ts
  end

  test "refuses what Fernet refuses", %{both: both} do
    for token <- @fixture["invalid"], do: assert(Cipher.decrypt(both, token) == :error)
    assert Cipher.rotate(both, hd(@fixture["invalid"])) == :error
  end

  test "drops blank, repeated and current previous keys" do
    cipher = Cipher.new("k", ["", "  ", "k", "old", "old"])
    assert length(cipher.previous) == 1
  end

  test "no cipher without a secret key" do
    assert Cipher.from_config(%{secret_key: nil}) == nil
    assert Cipher.from_config(%{secret_key: ""}) == nil
    assert %Cipher{} = Cipher.from_config(%{secret_key: "k", previous_secret_keys: ["p"]})
  end
end
