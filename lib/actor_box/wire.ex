defmodule ActorBox.Wire do
  @moduledoc """
  Small encoders that keep actor-box's JSON identical to the Python
  server's (pydantic) output.
  """

  @doc "A random (version 4) UUID as 32 lowercase hex digits, as `OpenHandsUUID` serializes."
  def uuid_hex do
    <<a::48, _::4, b::12, _::2, c::62>> = :crypto.strong_rand_bytes(16)
    <<a::48, 4::4, b::12, 2::2, c::62>> |> Base.encode16(case: :lower)
  end

  @doc "Now, in UTC, as pydantic serializes an aware datetime (`...Z`, microseconds)."
  def now_iso do
    DateTime.utc_now() |> DateTime.to_iso8601()
  end

  @doc "Whether `value` parses as a UUID the way pydantic accepts one (hex, dashes optional)."
  def uuid?(value) when is_binary(value) do
    hex = value |> String.trim_leading("urn:uuid:") |> String.replace("-", "")
    byte_size(hex) == 32 and match?({:ok, _}, Base.decode16(hex, case: :mixed))
  end

  def uuid?(_), do: false
end
