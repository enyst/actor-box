defmodule ActorBox.Cipher do
  @moduledoc """
  The SDK's `Cipher` (`openhands.sdk.utils.cipher`): Fernet tokens under a key
  derived from `OH_SECRET_KEY`, with `OH_PREVIOUS_SECRET_KEYS` still able to
  decrypt (`MultiFernet`), so the Python server and actor-box read each
  other's saved secrets.

  A key string becomes a Fernet key as `urlsafe_b64encode(sha256(key))`: the
  first 16 bytes of the digest sign (HMAC-SHA256) and the last 16 encrypt
  (AES-128-CBC, PKCS7). A token is `0x80 | timestamp (8 bytes, big endian) |
  IV (16) | ciphertext | HMAC (32)`, URL-safe base64 with padding. Decryption
  takes no TTL, as the SDK calls it, so the timestamp is not checked.
  """

  @version 0x80
  @prefix "gAAAAA"

  defstruct [:current, previous: []]

  @type t :: %__MODULE__{current: {binary, binary}, previous: [{binary, binary}]}

  @doc "The prefix every Fernet token starts with (`FERNET_TOKEN_PREFIX`)."
  def token_prefix, do: @prefix

  @doc """
  A cipher for `secret_key`, with `previous_keys` for decryption only. Blank
  previous keys, the current key and repeats are dropped, as the SDK does.
  """
  @spec new(String.t(), [String.t()]) :: t
  def new(secret_key, previous_keys \\ []) when is_binary(secret_key) do
    previous =
      previous_keys
      |> Enum.reject(&(String.trim(&1) == "" or &1 == secret_key))
      |> Enum.uniq()

    %__MODULE__{current: derive(secret_key), previous: Enum.map(previous, &derive/1)}
  end

  @doc "The cipher the configuration gives, or nil without a secret key."
  def from_config(%{secret_key: key} = config) when is_binary(key) and key != "",
    do: new(key, Map.get(config, :previous_secret_keys, []))

  def from_config(_config), do: nil

  defp derive(key) do
    <<signing::binary-16, encryption::binary-16>> = :crypto.hash(:sha256, key)
    {signing, encryption}
  end

  @doc "Encrypt under the current key. `nil` stays `nil`, as `None` does in the SDK."
  @spec encrypt(t, binary | nil) :: String.t() | nil
  def encrypt(_cipher, nil), do: nil

  def encrypt(%__MODULE__{current: key}, plaintext),
    do: encrypt_at(key, plaintext, System.os_time(:second), :crypto.strong_rand_bytes(16))

  @doc false
  def encrypt_at({signing, encryption}, plaintext, timestamp, iv) do
    padded = pkcs7_pad(plaintext)
    ciphertext = :crypto.crypto_one_time(:aes_128_cbc, encryption, iv, padded, true)
    body = <<@version, timestamp::unsigned-big-64, iv::binary, ciphertext::binary>>
    Base.url_encode64(body <> :crypto.mac(:hmac, :sha256, signing, body))
  end

  @doc """
  Decrypt with the current key, then each previous key in order. `:error`
  when none can (`InvalidToken`). `nil` decrypts to `{:ok, nil}`, as the SDK
  returns `None` for `None`.
  """
  @spec decrypt(t, String.t() | nil) :: {:ok, binary | nil} | :error
  def decrypt(_cipher, nil), do: {:ok, nil}

  def decrypt(cipher, token) when is_binary(token) do
    case decrypt_timestamped(cipher, token) do
      {:ok, plaintext, _timestamp} -> {:ok, plaintext}
      :error -> :error
    end
  end

  defp decrypt_timestamped(%__MODULE__{current: current, previous: previous}, token) do
    with {:ok, <<_version, timestamp::unsigned-big-64, _::binary>> = data} <- decode(token) do
      Enum.find_value([current | previous], :error, fn key ->
        case decrypt_with(key, data) do
          {:ok, plaintext} -> {:ok, plaintext, timestamp}
          :error -> nil
        end
      end)
    end
  end

  @doc "Whether `token` decrypts under the current key."
  def current?(%__MODULE__{current: current}, token) do
    case decode(token) do
      {:ok, data} -> match?({:ok, _}, decrypt_with(current, data))
      :error -> false
    end
  end

  @doc """
  `token` re-encrypted under the current key: unchanged when it already is,
  `:error` when no key decrypts it (`Cipher.rotate`). The token keeps its
  creation timestamp and gets a fresh IV, as `MultiFernet.rotate` does.
  """
  def rotate(cipher, token) do
    if current?(cipher, token) do
      {:ok, token}
    else
      case decrypt_timestamped(cipher, token) do
        {:ok, plaintext, timestamp} ->
          {:ok, encrypt_at(cipher.current, plaintext, timestamp, :crypto.strong_rand_bytes(16))}

        :error ->
          :error
      end
    end
  end

  defp decrypt_with({signing, encryption}, data) do
    size = byte_size(data)

    with true <- size >= 9 + 16 + 32,
         <<signed::binary-size(^size - 32), mac::binary-32>> <- data,
         true <- :crypto.hash_equals(:crypto.mac(:hmac, :sha256, signing, signed), mac),
         <<_version, _timestamp::binary-8, iv::binary-16, ciphertext::binary>> <- signed,
         true <- ciphertext != "" and rem(byte_size(ciphertext), 16) == 0 do
      :aes_128_cbc
      |> :crypto.crypto_one_time(encryption, iv, ciphertext, false)
      |> pkcs7_unpad()
    else
      _ -> :error
    end
  end

  # base64.urlsafe_b64decode without validation: "-_" map to "+/", other
  # characters outside the alphabet are discarded, and the padding must be
  # right. The token must then start with the version byte.
  defp decode(token) do
    cleaned =
      token
      |> String.replace(["-", "_"], fn
        "-" -> "+"
        "_" -> "/"
      end)
      |> String.replace(~r"[^A-Za-z0-9+/=]", "")

    case Base.decode64(cleaned) do
      {:ok, <<@version, _::binary-8, _::binary>> = data} -> {:ok, data}
      _ -> :error
    end
  end

  defp pkcs7_pad(data) do
    n = 16 - rem(byte_size(data), 16)
    data <> :binary.copy(<<n>>, n)
  end

  defp pkcs7_unpad(data) do
    size = byte_size(data)
    n = :binary.last(data)

    if n in 1..16 and n <= size and binary_part(data, size - n, n) == :binary.copy(<<n>>, n),
      do: {:ok, binary_part(data, 0, size - n)},
      else: :error
  end
end
