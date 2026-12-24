defmodule ActorBox.Tools.BinaryFeatures do
  @moduledoc """
  binaryornot's `_compute_features`: the 24 byte statistics of a chunk its
  decision tree (`ActorBox.Tools.BinaryCheck`) reads.

  The UTF-8, UTF-16 and UTF-32 checks are Python's codecs' rules; the CJK
  ones (GB2312, Big5, Shift-JIS, EUC-JP, EUC-KR) read tables taken from
  Python's codecs (`ActorBox.Tools.CJKCodecs`).
  """

  alias ActorBox.Tools.CJKCodecs

  @control Enum.to_list(0..31) -- [9, 10, 13]

  @doc "The features, a tuple of floats in binaryornot's order."
  def features(chunk, signatures) do
    bytes = :binary.bin_to_list(chunk)
    n = length(bytes)
    hist = Enum.frequencies(bytes)
    count = fn pred -> Enum.count(bytes, pred) end

    nulls = Map.get(hist, 0, 0)
    control = count.(&(&1 in @control))
    printable = count.(&(&1 >= 0x20 and &1 <= 0x7E))
    high = count.(&(&1 >= 0x80))

    indexed = Enum.with_index(bytes)
    even_nulls = Enum.count(indexed, fn {b, i} -> rem(i, 2) == 0 and b == 0 end)
    odd_nulls = Enum.count(indexed, fn {b, i} -> rem(i, 2) == 1 and b == 0 end)
    even_total = div(n + 1, 2)
    odd_total = div(n, 2)

    entropy =
      Enum.reduce(0..255, 0.0, fn byte, acc ->
        case Map.get(hist, byte, 0) do
          0 ->
            acc

          c ->
            p = c / n
            acc - p * :math.log2(p)
        end
      end)

    flag = fn bool -> if bool, do: 1.0, else: 0.0 end
    prefix = fn p -> String.starts_with?(chunk, p) end

    {run, _} =
      Enum.reduce(bytes, {0, 0}, fn b, {max, current} ->
        if (b >= 0x20 and b <= 0x7E) or b in [9, 10, 13],
          do: {max(max, current + 1), current + 1},
          else: {max, 0}
      end)

    cjk = fn codec -> if n >= 10, do: flag.(CJKCodecs.decodes?(chunk, codec)), else: 0.0 end

    {
      nulls / n,
      control / n,
      printable / n,
      high / n,
      flag.(String.valid?(chunk)),
      if(even_total > 0, do: even_nulls / even_total, else: 0),
      if(odd_total > 0, do: odd_nulls / odd_total, else: 0),
      entropy,
      flag.(prefix.(<<0xFF, 0xFE, 0, 0>>)),
      flag.(prefix.(<<0, 0, 0xFE, 0xFF>>)),
      flag.(prefix.(<<0xFF, 0xFE>>) and not prefix.(<<0xFF, 0xFE, 0, 0>>)),
      flag.(prefix.(<<0xFE, 0xFF>>)),
      flag.(prefix.(<<0xEF, 0xBB, 0xBF>>)),
      if(n >= 10, do: flag.(utf16?(chunk, :little)), else: 0.0),
      if(n >= 10, do: flag.(utf16?(chunk, :big)), else: 0.0),
      if(n >= 16, do: flag.(utf32?(chunk, :little)), else: 0.0),
      if(n >= 16, do: flag.(utf32?(chunk, :big)), else: 0.0),
      run / n,
      cjk.(:gb2312),
      cjk.(:big5),
      cjk.(:shift_jis),
      cjk.(:euc_jp),
      cjk.(:euc_kr),
      flag.(Enum.any?(signatures, prefix))
    }
  end

  defp utf16?(chunk, _endian) when rem(byte_size(chunk), 2) != 0, do: false

  defp utf16?(chunk, endian) do
    units =
      for <<unit::size(16) <- chunk>>,
        do: if(endian == :little, do: swap16(unit), else: unit)

    surrogates?(units)
  end

  defp swap16(unit),
    do: Bitwise.bor(Bitwise.bsr(unit, 8), Bitwise.band(Bitwise.bsl(unit, 8), 0xFF00))

  defp surrogates?([]), do: true

  defp surrogates?([high, low | rest]) when high in 0xD800..0xDBFF and low in 0xDC00..0xDFFF,
    do: surrogates?(rest)

  defp surrogates?([unit | _]) when unit in 0xD800..0xDFFF, do: false
  defp surrogates?([_ | rest]), do: surrogates?(rest)

  defp utf32?(chunk, _endian) when rem(byte_size(chunk), 4) != 0, do: false

  defp utf32?(chunk, endian) do
    codes =
      case endian do
        :little -> for <<c::little-size(32) <- chunk>>, do: c
        :big -> for <<c::big-size(32) <- chunk>>, do: c
      end

    Enum.all?(codes, &(&1 <= 0x10FFFF and &1 not in 0xD800..0xDFFF))
  end

  # GB2312 and EUC-KR: ASCII, or two bytes 0xA1-0xFE.
end
