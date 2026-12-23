defmodule ActorBox.Lax do
  @moduledoc """
  pydantic's lax-mode coercions for the scalar types, on JSON values (Python
  mode: what FastAPI validates after `json.loads`). Each returns `{:ok,
  value}` or `{:error, type, msg}` with pydantic's error type and message.

  Checked against pydantic 2 in the agent-server environment; the cases are
  in `config_test.exs` and `test/fixtures/init_request_fastapi.json`.
  """

  @int_string ~r/\A[+-]?[0-9]+(?:_[0-9]+)*(?:\.0+)?\z/
  @i64_max 9_223_372_036_854_775_807
  @i64_min -9_223_372_036_854_775_808

  @truthy ~w(1 on t true y yes)
  @falsy ~w(0 off f false n no)

  @doc "int: booleans, whole floats within 64 bits, and digit strings."
  def int(true), do: {:ok, 1}
  def int(false), do: {:ok, 0}
  def int(v) when is_integer(v), do: {:ok, v}

  def int(v) when v in [:nan, :inf, :neg_inf],
    do: {:error, "finite_number", "Input should be a finite number"}

  def int(v) when is_float(v) do
    cond do
      v != trunc(v) ->
        {:error, "int_from_float",
         "Input should be a valid integer, got a number with a fractional part"}

      v > @i64_max or v < @i64_min ->
        {:error, "int_parsing_size",
         "Unable to parse input string as an integer, exceeded maximum size"}

      true ->
        {:ok, trunc(v)}
    end
  end

  def int(v) when is_binary(v) do
    trimmed = String.trim(v)

    if Regex.match?(@int_string, trimmed) do
      [whole | _] = String.split(trimmed, ".")
      {:ok, whole |> String.replace("_", "") |> String.to_integer()}
    else
      {:error, "int_parsing",
       "Input should be a valid integer, unable to parse string as an integer"}
    end
  end

  def int(_), do: {:error, "int_type", "Input should be a valid integer"}

  @doc """
  float: numbers, booleans, and strings in Rust's float syntax plus `inf`,
  `infinity` and `nan` in any case. Underscores between digits are accepted
  only when the string has no surrounding whitespace, as pydantic does.
  Infinities and NaN are `:inf`, `:neg_inf` and `:nan`.
  """
  def float(true), do: {:ok, 1.0}
  def float(false), do: {:ok, 0.0}
  def float(v) when is_integer(v), do: {:ok, v * 1.0}
  def float(v) when is_float(v) or v in [:nan, :inf, :neg_inf], do: {:ok, v}

  def float(v) when is_binary(v) do
    trimmed = String.trim(v)
    digits = if trimmed == v, do: "[0-9]+(?:_[0-9]+)*", else: "[0-9]+"
    number = ~r/\A([+-]?)(#{digits})?(?:\.(#{digits})?)?(?:[eE]([+-]?#{digits}))?\z/

    cond do
      Regex.match?(~r/\A[+-]?(inf|infinity)\z/i, trimmed) ->
        {:ok, if(String.starts_with?(trimmed, "-"), do: :neg_inf, else: :inf)}

      Regex.match?(~r/\A[+-]?nan\z/i, trimmed) ->
        {:ok, :nan}

      match = Regex.run(number, trimmed) ->
        to_float(match)

      true ->
        float_parsing()
    end
  end

  def float(_), do: {:error, "float_type", "Input should be a valid number"}

  defp float_parsing,
    do:
      {:error, "float_parsing",
       "Input should be a valid number, unable to parse string as a number"}

  defp to_float([_, sign | parts]) do
    [int, frac, exp] = parts ++ List.duplicate("", 3 - length(parts))
    [int, frac, exp] = Enum.map([int, frac, exp], &String.replace(&1, "_", ""))

    if int == "" and frac == "" do
      float_parsing()
    else
      int = if int == "", do: "0", else: int
      frac = if frac == "", do: "0", else: frac
      exp = if exp == "", do: "0", else: exp

      sign = if sign == "-", do: "-", else: ""
      {:ok, ActorBox.PyJSON.float_from_parts(sign <> int, "." <> frac, "e" <> exp)}
    end
  end

  @doc "bool: booleans, 0 and 1 (also as floats), and the yes/no words in any case, untrimmed."
  def bool(v) when is_boolean(v), do: {:ok, v}
  def bool(v) when v === 1 or v === 1.0, do: {:ok, true}
  def bool(v) when v === 0 or v === 0.0, do: {:ok, false}

  def bool(v) when is_binary(v) do
    case String.downcase(v) do
      t when t in @truthy -> {:ok, true}
      f when f in @falsy -> {:ok, false}
      _ -> {:error, "bool_parsing", "Input should be a valid boolean, unable to interpret input"}
    end
  end

  # A whole number other than 0 and 1 cannot be interpreted; a fraction is
  # not a boolean at all.
  def bool(v) when is_float(v) and v != trunc(v),
    do: {:error, "bool_type", "Input should be a valid boolean"}

  def bool(v) when is_integer(v) or is_float(v),
    do: {:error, "bool_parsing", "Input should be a valid boolean, unable to interpret input"}

  def bool(_), do: {:error, "bool_type", "Input should be a valid boolean"}

  @doc "str: strings only; lax mode does not turn numbers into strings."
  def str(v) when is_binary(v), do: {:ok, v}
  def str(_), do: {:error, "string_type", "Input should be a valid string"}
end
