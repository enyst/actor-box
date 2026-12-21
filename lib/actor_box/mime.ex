defmodule ActorBox.Mime do
  @moduledoc """
  The content type Starlette's `FileResponse` gives a file:
  `mimetypes.guess_type(path)[0]`, else `application/octet-stream`.

  Python starts from its built-in tables (`priv/python/mimetypes.json`, from
  `scripts/fixtures/gen_mime.py`) and then reads the system's `mime.types`
  files in `mimetypes.knownfiles` order, each entry overriding. actor-box
  does the same, once, so a file gets the type the Python server would
  give it on the same machine.
  """

  @external_resource "priv/python/mimetypes.json"
  @python "priv/python/mimetypes.json" |> File.read!() |> JSON.decode!()

  @doc "The type for a file path, as `mimetypes.guess_type(path)[0]`."
  @spec guess(String.t()) :: String.t() | nil
  def guess(path) do
    %{suffix: suffix, encodings: encodings, types: types} = tables()
    {base, ext} = splitext(path)
    {base, ext} = unsuffix(base, ext, suffix)

    ext =
      if Map.has_key?(encodings, ext),
        do: base |> splitext() |> elem(1),
        else: ext

    Map.get(types, String.downcase(ext))
  end

  defp unsuffix(base, ext, suffix) do
    case Map.fetch(suffix, String.downcase(ext)) do
      {:ok, replacement} ->
        (base <> replacement) |> splitext() |> then(&unsuffix(elem(&1, 0), elem(&1, 1), suffix))

      :error ->
        {base, ext}
    end
  end

  @doc "`posixpath.splitext`: leading dots of the file name are not an extension."
  def splitext(path) do
    sep = last_index(path, "/")
    dot = last_index(path, ".")

    if dot > sep and String.trim_leading(binary_part(path, sep + 1, dot - sep - 1), ".") != "" do
      {binary_part(path, 0, dot), binary_part(path, dot, byte_size(path) - dot)}
    else
      {path, ""}
    end
  end

  defp last_index(string, char) do
    case :binary.matches(string, char) do
      [] -> -1
      matches -> matches |> List.last() |> elem(0)
    end
  end

  defp tables do
    case :persistent_term.get(__MODULE__, nil) do
      nil ->
        tables = load(@python["knownfiles"])
        :persistent_term.put(__MODULE__, tables)
        tables

      tables ->
        tables
    end
  end

  @doc false
  def load(files) do
    types =
      files
      |> Enum.filter(&File.regular?/1)
      |> Enum.reduce(@python["types_map"], fn file, acc ->
        file |> File.read!() |> read_types(acc)
      end)

    %{suffix: @python["suffix_map"], encodings: @python["encodings_map"], types: types}
  end

  # `MimeTypes.readfp`: the first word is the type, the rest are
  # extensions, and a word starting with "#" ends the line.
  defp read_types(text, acc) do
    text
    |> String.split(["\r\n", "\n", "\r"])
    |> Enum.reduce(acc, fn line, acc ->
      words = line |> String.split() |> Enum.take_while(&(not String.starts_with?(&1, "#")))

      case words do
        [type | suffixes] -> Enum.reduce(suffixes, acc, &Map.put(&2, "." <> &1, type))
        [] -> acc
      end
    end)
  end
end
