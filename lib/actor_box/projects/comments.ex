defmodule ActorBox.Projects.Comments do
  @moduledoc """
  Comments on a project's Markdown artifacts: the Python server's
  `ProjectCommentStore` and `plain_text` (`project_comments.py`).

  The comments on one artifact are one JSON file,
  `<project files>/comments/<name>.json` (`{"comments": [...]}`, written as
  `model_dump_json()`), under the project's files lock. A thread starts
  with a comment that has no parent; a reply to a reply joins the same
  thread and carries no anchor. Only a thread's first comment is resolved
  or reopened.
  """

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Projects.{Artifacts, Files}
  alias ActorBox.Settings.Model

  @doc "`takes_comments`: Markdown files."
  def takes_comments?(name) do
    lower = String.downcase(name)
    String.ends_with?(lower, ".md") or String.ends_with?(lower, ".markdown")
  end

  # uuid4().hex, or the test seam's next id (`:comment_ids`).
  defp new_hex do
    case Application.get_env(:actor_box, :comment_ids) do
      fun when is_function(fun, 0) -> fun.()
      _ -> ActorBox.Wire.uuid_hex()
    end
  end

  @doc "Every comment on the artifact, oldest first."
  def list(hex, name), do: read(Artifacts.comments_file(hex, name))

  @doc """
  Starts a thread, or replies to one (`parent_id`). `{:ok, comment}` or
  `:not_found` when the parent names no comment on this artifact.
  """
  def add(hex, name, fields) do
    path = Artifacts.comments_file(hex, name)

    Files.with_lock(hex, fn ->
      comments = read(path)

      parent =
        case fields.parent_id do
          nil -> {:ok, nil}
          id -> find(comments, id)
        end

      with {:ok, parent} <- parent do
        {parent_id, anchor} =
          case parent do
            nil -> {nil, fields.anchor}
            p -> {Object.get(p, "parent_id") || Object.get(p, "id"), nil}
          end

        comment =
          PyJSON.object(
            id: binary_part(new_hex(), 0, 12),
            parent_id: parent_id,
            version: fields.version,
            anchor: anchor,
            body: fields.body,
            by: fields.by,
            by_name: fields.by_name,
            created_at: ActorBox.Wire.now_iso(),
            resolved_at: nil,
            resolved_by: nil,
            resolved_by_name: nil
          )

        write(path, comments ++ [comment])
        {:ok, comment}
      end
    end)
  end

  @doc """
  Resolves or reopens the thread `comment_id` belongs to: `{:ok, first
  comment}` or `:not_found`. Reopening clears who resolved it.
  """
  def set_resolved(hex, name, comment_id, resolved, by, by_name) do
    path = Artifacts.comments_file(hex, name)

    Files.with_lock(hex, fn ->
      comments = read(path)

      with {:ok, found} <- find(comments, comment_id) do
        root = Object.get(found, "parent_id") || Object.get(found, "id")

        {at, who, who_name} =
          if resolved, do: {ActorBox.Wire.now_iso(), by, by_name}, else: {nil, nil, nil}

        updated =
          Enum.map(comments, fn c ->
            if Object.get(c, "id") == root,
              do:
                c
                |> Object.put("resolved_at", at)
                |> Object.put("resolved_by", who)
                |> Object.put("resolved_by_name", who_name),
              else: c
          end)

        write(path, updated)
        find(updated, root)
      end
    end)
  end

  defp find(comments, id) do
    case Enum.find(comments, &(Object.get(&1, "id") == id)) do
      nil -> :not_found
      found -> {:ok, found}
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, raw} ->
        with {:ok, %Object{} = data} <- PyJSON.decode(raw),
             list when is_list(list) <- Object.get(data, "comments", []),
             {:ok, comments} <- validate_all(list) do
          comments
        else
          _ -> raise ActorBox.Unhandled, "#{path}: comments file is not valid"
        end

      {:error, :enoent} ->
        []

      {:error, reason} ->
        raise File.Error, reason: reason, action: "read file", path: path
    end
  end

  defp validate_all(list) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      case Model.validate("ArtifactComment", item) do
        {:ok, model} -> {:cont, {:ok, [Model.dump(model, :json) | acc]}}
        {:error, _} -> {:halt, :invalid}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      other -> other
    end
  end

  defp write(path, comments) do
    File.mkdir_p!(Path.dirname(path))

    tmp =
      Path.join(Path.dirname(path), ".#{Path.basename(path)}.#{binary_part(new_hex(), 0, 8)}.tmp")

    try do
      File.write!(tmp, PyJSON.encode_pydantic!(PyJSON.object(comments: comments)))
      File.rename!(tmp, path)
    after
      File.rm(tmp)
    end
  end

  ## Quotes in the rendered text

  @link ~r/!?\[([^\]]*)\]\([^)]*\)/u
  @markers ~r/[*`~]+|(?<!\w)_+|_+(?!\w)/u
  @line_start ~r/^\s{0,3}(?:\#{1,6}\s+|>\s?|[-*+]\s+(?:\[[ xX]\]\s+)?|\d+[.)]\s+)/mu
  @table_pipes ~r/\s*\|\s*/u
  @space ~r/\s+/u
  @fenced ~r/^ {0,3}(`{3,}|~{3,})[^\n]*\n(.*?)^ {0,3}\1[`~]*[ \t]*$/msu
  @inline_code ~r/(?<!`)(`+)(?!`)(.+?)(?<!`)\1(?!`)/su
  @held ~r/\x00(\d+)\x00/u

  @doc """
  `plain_text`: Markdown with its inline markers removed and whitespace
  folded to spaces; code kept as written.
  """
  def plain_text(markdown) do
    text = markdown |> String.replace("\r\n", "\n") |> String.replace("\r", "\n")
    {text, held} = hold(@fenced, text, [], 2)
    {text, held} = hold(@inline_code, text, held, 2)

    text =
      text
      |> then(&Regex.replace(@link, &1, "\\1"))
      |> then(&Regex.replace(@line_start, &1, ""))
      |> then(&Regex.replace(@markers, &1, ""))
      |> then(&Regex.replace(@table_pipes, &1, " "))

    held = held |> Enum.reverse() |> List.to_tuple()

    text =
      Regex.replace(@held, text, fn _, n -> elem(held, String.to_integer(n)) end)

    @space |> Regex.replace(text, " ") |> String.trim()
  end

  # Each match replaced by a placeholder, its group `group` kept aside.
  defp hold(regex, text, held, group) do
    matches = Regex.scan(regex, text, return: :index)
    replace(text, matches, 0, [], held, group)
  end

  defp replace(text, [], pos, acc, held, _group),
    do:
      {IO.iodata_to_binary(Enum.reverse([binary_part(text, pos, byte_size(text) - pos) | acc])),
       held}

  defp replace(text, [match | rest], pos, acc, held, group) do
    {start, len} = hd(match)
    {gstart, glen} = Enum.at(match, group)
    kept = binary_part(text, gstart, glen)
    marker = <<0>> <> Integer.to_string(length(held)) <> <<0>>

    replace(
      text,
      rest,
      start + len,
      [marker, binary_part(text, pos, start - pos) | acc],
      [kept | held],
      group
    )
  end

  @doc "`quote_found`: the quote, whitespace folded, appears in `plain`."
  def quote_found?(quote, plain) do
    needle = @space |> Regex.replace(quote, " ") |> String.trim()
    needle != "" and String.contains?(plain, needle)
  end
end
