defmodule ActorBox.PyJSONTest do
  use ExUnit.Case, async: true

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  @cases "test/fixtures/pyjson_cases.json" |> File.read!() |> JSON.decode!()

  # The one case Elixir strings cannot hold (see the moduledoc).
  @lone_surrogate ~S("\ud83d")

  # The fixture's canonical form, from Python: order kept, floats as repr,
  # strings as json.dumps(ensure_ascii=True).
  defp canon(%Object{pairs: pairs}),
    do: "{" <> Enum.map_join(pairs, ",", fn {k, v} -> canon(k) <> ":" <> canon(v) end) <> "}"

  defp canon(list) when is_list(list), do: "[" <> Enum.map_join(list, ",", &canon/1) <> "]"
  defp canon(nil), do: "null"
  defp canon(bool) when is_boolean(bool), do: to_string(bool)
  defp canon(int) when is_integer(int), do: Integer.to_string(int)
  defp canon(string) when is_binary(string), do: ascii_string(string)
  defp canon(float), do: PyJSON.float_repr(float)

  defp ascii_string(string) do
    escaped =
      string
      |> String.to_charlist()
      |> Enum.map_join(fn
        c when c > 0xFFFF ->
          c = c - 0x10000
          u(0xD800 + Bitwise.bsr(c, 10)) <> u(0xDC00 + Bitwise.band(c, 0x3FF))

        c when c > 0x7E or c < 0x20 ->
          case c do
            ?\n -> "\\n"
            ?\r -> "\\r"
            ?\t -> "\\t"
            ?\b -> "\\b"
            ?\f -> "\\f"
            _ -> u(c)
          end

        ?" ->
          "\\\""

        ?\\ ->
          "\\\\"

        c ->
          <<c>>
      end)

    "\"" <> escaped <> "\""
  end

  defp u(c), do: "\\u" <> String.pad_leading(String.downcase(Integer.to_string(c, 16)), 4, "0")

  test "decoding matches Python's json.loads, value or error and position" do
    for %{"in" => latin1} = expected <- @cases, latin1 != @lone_surrogate do
      bytes = :unicode.characters_to_binary(latin1, :unicode, :latin1)

      case expected do
        %{"ok" => canonical} ->
          assert {:ok, value} = PyJSON.decode(bytes), "#{inspect(latin1)}"
          assert canon(value) == canonical, "#{inspect(latin1)}"

        %{"error" => msg, "pos" => pos} ->
          assert {:error, %PyJSON.DecodeError{msg: ^msg, pos: ^pos}} = PyJSON.decode(bytes),
                 "#{inspect(latin1)} should fail with #{msg} at #{pos}"

        %{"exception" => "UnicodeDecodeError"} ->
          assert PyJSON.decode(bytes) == {:error, :encoding}
      end
    end
  end

  test "encoding matches Starlette's JSONResponse" do
    assert PyJSON.encode!(PyJSON.object(b: 1, a: [true, nil, 1.0e20, 0.5, "é\n\u0001\"\\"])) ==
             ~S({"b":1,"a":[true,null,1e+20,0.5,"é\n\u0001\"\\"]})

    assert PyJSON.encode!(%{"detail" => "x"}) == ~S({"detail":"x"})
    assert_raise ArgumentError, fn -> PyJSON.encode!([:nan]) end
  end

  test "floats are spelled as Python's repr" do
    for {float, repr} <- [
          {0.0, "0.0"},
          {-0.0, "-0.0"},
          {1.0, "1.0"},
          {100.0, "100.0"},
          {0.1, "0.1"},
          {1.0e15, "1000000000000000.0"},
          {1.0e16, "1e+16"},
          {1.2345678901234568e17, "1.2345678901234568e+17"},
          {0.0001, "0.0001"},
          {1.0e-5, "1e-05"},
          {-1.5e-7, "-1.5e-07"},
          {123.456, "123.456"},
          {5.0e-324, "5e-324"},
          {1.7976931348623157e308, "1.7976931348623157e+308"}
        ] do
      assert PyJSON.float_repr(float) == repr
    end
  end
end
