defmodule ActorBox.Tools.Terminal.Text do
  @moduledoc """
  Python `str` operations the terminal's output handling uses, on UTF-8
  binaries: `strip`/`lstrip`/`rstrip` with Python's whitespace (what
  `str.isspace` says, not just ASCII), `splitlines` (Python's line
  boundaries), and lengths and slices in code points.
  """

  @space "\\t\\n\\x{0b}\\x{0c}\\r\\x{1c}-\\x{1f} \\x{85}\\x{a0}\\x{1680}\\x{2000}-\\x{200a}\\x{2028}\\x{2029}\\x{202f}\\x{205f}\\x{3000}"
  @leading Regex.compile!("\\A[#{@space}]+", "u")
  @trailing Regex.compile!("[#{@space}]+\\z", "u")
  @line_break Regex.compile!(
                "\\r\\n|[\\n\\r\\x{0b}\\x{0c}\\x{1c}\\x{1d}\\x{1e}\\x{85}\\x{2028}\\x{2029}]",
                "u"
              )

  def strip(text), do: text |> lstrip() |> rstrip()
  def lstrip(text), do: Regex.replace(@leading, text, "")
  def rstrip(text), do: Regex.replace(@trailing, text, "")

  @doc "`str.splitlines()`."
  def splitlines(""), do: []

  def splitlines(text) do
    parts = Regex.split(@line_break, text)
    if List.last(parts) == "", do: Enum.drop(parts, -1), else: parts
  end

  @doc "`str.splitlines(keepends=True)`."
  def splitlines_keepends(""), do: []

  def splitlines_keepends(text) do
    @line_break
    |> Regex.split(text, include_captures: true)
    |> Enum.chunk_every(2)
    |> Enum.map(&Enum.join/1)
    |> Enum.reject(&(&1 == ""))
  end

  defdelegate cp_length(text), to: ActorBox.Tools.FileEditor
  defdelegate cp_slice(text, start, length), to: ActorBox.Tools.FileEditor

  @doc "`text.removeprefix(prefix)`."
  def remove_prefix(text, ""), do: text

  def remove_prefix(text, prefix) do
    if String.starts_with?(text, prefix),
      do: binary_part(text, byte_size(prefix), byte_size(text) - byte_size(prefix)),
      else: text
  end
end
