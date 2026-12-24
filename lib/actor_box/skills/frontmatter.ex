defmodule ActorBox.Skills.Frontmatter do
  @moduledoc """
  `frontmatter.load(io)` (python-frontmatter, as the SDK's skill loader
  calls it): the text stripped as `str.strip()` does, a YAML block between
  two `---` lines (`^-{3,}\\s*$`, multiline) or else a JSON one between `{`
  and `}` lines, parsed with `ActorBox.Skills.YAML` / Python's `json.loads`.
  No frontmatter (or only one delimiter) leaves the whole stripped text as
  the content; frontmatter that is not a mapping gives no metadata.

  `Post(content, handler, **metadata)` takes the keys as keyword arguments,
  so a key that is not a string, or is `content` or `handler`, is a
  `TypeError` there: an error here too.
  """

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Skills.YAML

  @space "\\t\\n\\x{0b}\\f\\r \\x{1c}-\\x{1f}\\x{85}\\x{a0}\\x{1680}\\x{2000}-\\x{200a}\\x{2028}\\x{2029}\\x{202f}\\x{205f}\\x{3000}"
  @yaml_boundary Regex.compile!("^-{3,}[#{@space}]*$", "mu")
  @json_boundary ~r/^(?:{|})$/mu

  @doc "`{:ok, metadata, content}` (metadata a `PyJSON.Object`) or `{:error, message}`."
  def load(text) do
    text = text |> String.replace("\r\n", "\n") |> py_strip()

    cond do
      Regex.match?(~r/\A-{3,}[#{@space}]*$/mu, text) -> split(text, @yaml_boundary, :yaml)
      Regex.match?(~r/\A(?:{|})$/mu, text) -> split(text, @json_boundary, :json)
      true -> {:ok, %Object{}, text}
    end
  end

  defp split(text, boundary, kind) do
    case Regex.split(boundary, text, parts: 3) do
      [_, fm, content] ->
        with {:ok, data} <- parse(kind, fm),
             {:ok, metadata} <- metadata(data),
             do: {:ok, metadata, py_strip(content)}

      _ ->
        {:ok, %Object{}, text}
    end
  end

  defp parse(:yaml, fm), do: YAML.load(fm)

  defp parse(:json, fm) do
    case PyJSON.decode("{" <> fm <> "}") do
      {:ok, data} -> {:ok, data}
      {:error, error} -> {:error, Exception.message(error)}
    end
  end

  defp metadata(%Object{pairs: pairs} = data) do
    case Enum.find(pairs, fn {k, _} -> not is_binary(k) end) do
      {_, _} ->
        {:error, "keywords must be strings"}

      nil ->
        case Enum.find(pairs, fn {k, _} -> k in ["content", "handler"] end) do
          {k, _} -> {:error, "Post.__init__() got multiple values for argument '#{k}'"}
          nil -> {:ok, data}
        end
    end
  end

  defp metadata(_), do: {:ok, %Object{}}

  @doc "Python's `str.strip()` (Unicode whitespace)."
  def py_strip(text), do: ActorBox.Settings.Validators.py_strip(text)
end
