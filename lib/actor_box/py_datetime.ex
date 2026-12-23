defmodule ActorBox.PyDatetime do
  @moduledoc """
  A pydantic `datetime` field: what it accepts in lax mode (RFC 3339 text,
  with `T` or a space, optional seconds, fraction and offset; a bare date;
  a Unix timestamp in seconds, or milliseconds past 2e10) and how it writes
  the value back in JSON (`2026-12-23T19:23:19.349266Z`: microseconds only
  when there are any, `Z` for a zero offset, nothing for a naive value).

  A validated datetime is held as that JSON text, so dumping writes it
  unchanged; `sort_key/1` orders such texts as Python compares aware
  datetimes (a naive one read as UTC, as the conversation search does).
  """

  @re ~r/\A(\d{4})-(\d{2})-(\d{2})(?:[Tt ](\d{2}):(\d{2})(?::(\d{2})(?:[.,](\d+))?)?(?:([Zz])|([+-])(\d{2}):?(\d{2}))?)?\z/

  @doc "`{:ok, json_text}` or `{:error, type, message}`."
  def parse(input) when is_binary(input) do
    case Regex.run(@re, input, capture: :all_but_first) do
      nil ->
        timestamp_text(input)

      parts ->
        from_parts(parts ++ List.duplicate("", 11 - length(parts)))
    end
  end

  def parse(input) when is_integer(input) or is_float(input), do: from_timestamp(input)

  def parse(_input), do: {:error, "datetime_type", "Input should be a valid datetime"}

  defp timestamp_text(input) do
    cond do
      input =~ ~r/\A-?\d+\z/ ->
        from_timestamp(String.to_integer(input))

      input =~ ~r/\A-?\d+\.\d+\z/ ->
        from_timestamp(String.to_float(input))

      true ->
        {:error, "datetime_from_date_parsing",
         "Input should be a valid datetime or date, " <>
           if(byte_size(input) < 10, do: "input is too short", else: "invalid character in year")}
    end
  end

  defp from_timestamp(number) do
    seconds = if abs(number) > 20_000_000_000, do: number / 1000, else: number
    micro = round(seconds * 1_000_000)

    case DateTime.from_unix(micro, :microsecond) do
      {:ok, dt} -> {:ok, format(DateTime.to_naive(dt), 0)}
      _ -> {:error, "datetime_parsing", "Input should be a valid datetime, value is out of range"}
    end
  end

  defp from_parts([y, mo, d, h, mi, s, frac, z, sign, oh, om]) do
    micro =
      case frac do
        "" ->
          0

        digits ->
          digits |> String.slice(0, 6) |> String.pad_trailing(6, "0") |> String.to_integer()
      end

    offset =
      cond do
        z != "" ->
          0

        sign != "" ->
          (String.to_integer(oh) * 60 + String.to_integer(om)) * if(sign == "-", do: -1, else: 1)

        true ->
          nil
      end

    with {:ok, date} <- Date.new(int(y), int(mo), int(d)),
         {:ok, time} <- Time.new(int(h), int(mi), int(s), {micro, 6}),
         {:ok, naive} <- NaiveDateTime.new(date, time) do
      {:ok, format(naive, offset)}
    else
      _ ->
        # speedate's reason, for a date out of range.
        reason =
          cond do
            int(mo) not in 1..12 ->
              ", month value is outside expected range of 1-12"

            not match?({:ok, _}, Date.new(int(y), int(mo), int(d))) ->
              ", day value is outside expected range"

            true ->
              ""
          end

        {:error, "datetime_from_date_parsing",
         "Input should be a valid datetime or date" <> reason}
    end
  end

  defp int(""), do: 0
  defp int(text), do: String.to_integer(text)

  defp format(%NaiveDateTime{} = naive, offset) do
    {micro, _} = naive.microsecond
    base = naive |> NaiveDateTime.truncate(:second) |> NaiveDateTime.to_iso8601()
    frac = if micro == 0, do: "", else: "." <> String.pad_leading("#{micro}", 6, "0")
    base <> frac <> zone(offset)
  end

  defp zone(nil), do: ""
  defp zone(0), do: "Z"

  defp zone(minutes) do
    sign = if minutes < 0, do: "-", else: "+"
    m = abs(minutes)
    sign <> pad(div(m, 60)) <> ":" <> pad(rem(m, 60))
  end

  defp pad(n), do: String.pad_leading("#{n}", 2, "0")

  @doc """
  Microseconds since the epoch in UTC, for ordering: a naive value counts
  as UTC (`date.replace(tzinfo=UTC)`).
  """
  def sort_key(text) do
    [_, y, mo, d, h, mi, s, frac, z, sign, oh, om] =
      Regex.run(@re, text) ++ List.duplicate("", 12 - length(Regex.run(@re, text)))

    micro =
      if frac == "", do: 0, else: frac |> String.pad_trailing(6, "0") |> String.to_integer()

    offset =
      cond do
        z != "" or sign == "" -> 0
        true -> (int(oh) * 60 + int(om)) * if(sign == "-", do: -1, else: 1)
      end

    {:ok, naive} = NaiveDateTime.new(int(y), int(mo), int(d), int(h), int(mi), int(s), {micro, 6})
    seconds = NaiveDateTime.diff(naive, ~N[1970-01-01 00:00:00], :microsecond)
    seconds - offset * 60 * 1_000_000
  end

  @doc "The UTC datetime of a file's mtime in nanoseconds, as JSON text."
  def from_ns(ns) do
    {:ok, dt} = DateTime.from_unix(div(ns, 1000), :microsecond)
    format(DateTime.to_naive(dt), 0)
  end
end
