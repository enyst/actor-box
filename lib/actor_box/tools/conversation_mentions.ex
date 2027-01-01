defmodule ActorBox.Tools.ConversationMentions do
  @moduledoc """
  `find_conversations` and `read_conversation` (openhands-tools
  `conversation_mentions/impl.py`).

  As in Python, both read this server over its own read routes, with the
  internal credential: `find_conversations` pages through
  `GET /api/conversations/search` (newest activity first, at most 5 pages
  of 100) for titles that hold every word of the query, leaving out the
  calling conversation; `read_conversation` reads a conversation's record
  and its latest messages and `finish` texts.
  """

  alias ActorBox.{InternalCredential, PyJSON}
  alias ActorBox.Projects.Prompts
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Validators
  alias ActorBox.Tools.Project

  @kind "ConversationMentionsObservation"

  # TIMEOUT_SECONDS, PAGE_SIZE, SEARCH_PAGES, MESSAGE_TEXT_MAX
  @timeout 30
  @page_size 100
  @search_pages 5
  @message_text_max 2000

  @more_history "This leaves out earlier messages, tool calls and the rest of long texts. " <>
                  "If you need more, look the conversation up by its id, {hex_id}, on this " <>
                  "server, for example with the OpenHands SDK skill, or with the OpenHands " <>
                  "API if you are running in a cloud sandbox"

  # _MENTION_OR_ID: an id with or without dashes, after an optional
  # `conversation:`; the first one in the text.
  @mention_or_id ~r/(?:conversation:)?([0-9a-fA-F]{8}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{12})/

  @tools ~w(find_conversations read_conversation)

  @doc "The tools run here."
  def tools, do: @tools

  @doc """
  Run `name` on `action` (an `Object`) for the conversation whose folder is
  `context.conv_dir`: its observation.
  """
  def run("find_conversations", %Object{} = action, context) do
    own = Path.basename(context.conv_dir)
    query = Object.get(action, "query") || ""
    limit = Object.get(action, "limit") || 10
    words = query |> py_lower() |> Prompts.py_split()

    case search(own, words, limit, nil, @search_pages, []) do
      {:error, {:status, _, why}} ->
        error("Could not list conversations: #{why}")

      {:error, why} ->
        error("Could not list conversations: #{why}")

      {:ok, found} ->
        found = Enum.take(found, limit)
        query = Prompts.py_strip(query)

        cond do
          found == [] and query != "" ->
            ok("No conversation title matches #{Validators.py_repr(query)}.")

          found == [] ->
            ok("There are no other conversations.")

          true ->
            heading =
              if query != "",
                do: "Conversations whose title matches #{Validators.py_repr(query)}",
                else: "Latest conversations"

            ok("#{heading}, newest activity first:\n" <> Enum.map_join(found, "\n", &line/1))
        end
    end
  end

  def run("read_conversation", %Object{} = action, _context) do
    target = Object.get(action, "conversation") || ""

    case Regex.run(@mention_or_id, target, capture: :all_but_first) do
      nil ->
        error("#{Validators.py_repr(target)} is not a conversation mention or id.")

      [id] ->
        hex = id |> String.replace("-", "") |> String.downcase()
        read(hex, Object.get(action, "limit") || 20)
    end
  end

  ## find_conversations

  defp search(_own, _words, _limit, _page_id, 0, found), do: {:ok, Enum.reverse(found)}

  defp search(own, words, limit, page_id, pages_left, found) do
    params = [limit: @page_size, sort_order: "UPDATED_AT_DESC"] ++ some(page_id: page_id)

    with {:ok, page} <- get("/api/conversations/search", params),
         {:ok, items} <- field(page, "items") do
      found =
        Enum.reduce(items, found, fn item, acc ->
          title = (Object.get(item, "title") || "") |> py_lower()

          if same_id?(Object.get(item, "id"), own) or
               not Enum.all?(words, &String.contains?(title, &1)),
             do: acc,
             else: [item | acc]
        end)

      next = Object.get(page, "next_page_id")

      if length(found) >= limit or next in [nil, ""],
        do: {:ok, Enum.reverse(found)},
        else: search(own, words, limit, next, pages_left - 1, found)
    end
  end

  # _same_id: UUID(str(value)) == own; a value that is no UUID is another.
  defp same_id?(value, own) when is_binary(value) do
    case Project.py_uuid_hex(value) do
      {:ok, hex} -> hex == own
      :error -> false
    end
  end

  defp same_id?(_value, _own), do: false

  # _conversation_line
  defp line(item) do
    mention = Prompts.mention(Object.get(item, "title"), Object.get(item, "id"))
    status = truthy(Object.get(item, "execution_status")) || "unknown"

    updated =
      (truthy(Object.get(item, "updated_at")) || "")
      |> to_string()
      |> String.slice(0, 16)
      |> String.replace("T", " ")

    "- #{mention}: #{status}, last active #{updated} UTC"
  end

  ## read_conversation

  defp read(hex, limit) do
    with {:ok, info} <- get("/api/conversations/#{hex}", []),
         {:ok, messages} <- messages(hex, limit) do
      mention = Prompts.mention(Object.get(info, "title"), hex)
      status = truthy(Object.get(info, "execution_status")) || "unknown"

      if messages == [] do
        ok("#{mention} (#{status}) has no messages yet.")
      else
        ok(
          "Latest #{length(messages)} messages of #{mention} (#{status}), oldest first. " <>
            String.replace(@more_history, "{hex_id}", hex) <>
            ":\n\n" <> Enum.join(messages, "\n\n")
        )
      end
    else
      {:error, {:status, 404, _}} -> error("There is no conversation #{hex}.")
      {:error, {:status, _, why}} -> error("Could not read conversation #{hex}: #{why}")
      {:error, why} -> error("Could not read conversation #{hex}: #{why}")
    end
  end

  # _messages: the latest messages and agent actions (finish texts), the
  # latest edit of each message as its text, sorted by timestamp, the last
  # `limit` of them.
  defp messages(hex, limit) do
    path = "/api/conversations/#{hex}/events/search"

    with {:ok, messages} <-
           items(path, kind: "MessageEvent", sort_order: "TIMESTAMP_DESC", limit: limit),
         {:ok, actions} <-
           items(path,
             kind: "ActionEvent",
             source: "agent",
             sort_order: "TIMESTAMP_DESC",
             limit: 100
           ),
         {:ok, edit_events} <-
           items(path, kind: "MessageEditEvent", sort_order: "TIMESTAMP_DESC", limit: 100) do
      edits =
        Enum.reduce(edit_events, %{}, fn edit, acc ->
          Map.put_new(acc, Object.get(edit, "target_event_id"), Object.get(edit, "text"))
        end)

      lines =
        for event <- messages ++ actions,
            line = message_line(event, Map.get(edits, Object.get(event, "id") || "")),
            line != nil,
            do: {Object.get(event, "timestamp"), line}

      {:ok,
       lines
       |> Enum.sort_by(&elem(&1, 0))
       |> Enum.take(-limit)
       |> Enum.map(&elem(&1, 1))}
    end
  end

  defp items(path, params) do
    with {:ok, page} <- get(path, params), do: field(page, "items")
  end

  # _message_line: one transcript line for a message or a finish, nil for
  # the rest; `edited` is the message's latest edited text.
  defp message_line(event, edited) do
    case line_parts(event) do
      nil ->
        nil

      {who, text} ->
        {who, text} = if edited != nil, do: {who <> ", edited", edited}, else: {who, text}
        text = Prompts.py_strip(text || "")

        cond do
          text == "" ->
            nil

          length(String.codepoints(text)) > @message_text_max ->
            cut = text |> String.codepoints() |> Enum.take(@message_text_max) |> Enum.join()
            "[#{who}] " <> py_rstrip(cut) <> " [... cut]"

          true ->
            "[#{who}] #{text}"
        end
    end
  end

  defp line_parts(event) do
    case Object.get(event, "kind") do
      "MessageEvent" ->
        message = Object.get(event, "llm_message") || %Object{}

        text =
          for part <- List.wrap(Object.get(message, "content")),
              Object.get(part, "type") == "text",
              into: "",
              do: Object.get(part, "text") || ""

        source = Object.get(event, "source")
        sender = truthy(Object.get(event, "sender"))

        who =
          cond do
            sender != nil -> "#{py_str(source)}, from #{sender}"
            source == "user" -> "the user"
            true -> py_str(source)
          end

        {who, text}

      "ActionEvent" ->
        action = Object.get(event, "action") || %Object{}

        if Object.get(action, "kind") == "FinishAction",
          do: {"agent (finish)", Object.get(action, "message") || ""},
          else: nil

      _ ->
        nil
    end
  end

  ## Requests

  # GET `path` through the router in process: {:ok, decoded JSON}, or
  # {:error, why} in Python's words (_failure); a refusal carries its
  # status as {:status, status, why}.
  defp get(path, params) do
    query = if params == [], do: "", else: "?" <> URI.encode_query(params)

    case Project.dispatch("GET", path <> query, InternalCredential.headers(), "", @timeout * 1000) do
      :timeout ->
        {:error, "the server did not answer within #{@timeout} seconds"}

      {status, raw} ->
        decoded =
          case PyJSON.decode(raw) do
            {:ok, value} -> {:ok, value}
            _ -> :error
          end

        cond do
          status >= 400 ->
            detail = Project.response_detail(raw, elem_or_nil(decoded))
            {:error, {:status, status, "the server answered #{status}: #{detail}"}}

          decoded == :error ->
            {:error, "JSONDecodeError: Expecting value: line 1 column 1 (char 0)"}

          true ->
            decoded
        end
    end
  end

  defp elem_or_nil({:ok, value}), do: value
  defp elem_or_nil(:error), do: nil

  defp field(%Object{} = page, key) do
    if Object.has_key?(page, key),
      do: {:ok, List.wrap(Object.get(page, key))},
      else: {:error, "KeyError: #{Validators.py_repr(key)}"}
  end

  defp field(_page, _key), do: {:error, "TypeError: the answer is not an object"}

  ## Helpers

  defp some(pairs), do: Enum.reject(pairs, fn {_, v} -> v == nil end)

  defp truthy(value) when value in [nil, "", false], do: nil
  defp truthy(value), do: value

  defp py_str(nil), do: "None"
  defp py_str(value) when is_binary(value), do: value
  defp py_str(value), do: Validators.py_str(value)

  # str.lower(): full case mapping, with the final sigma (Elixir's :greek
  # mode adds only that rule).
  defp py_lower(text), do: String.downcase(text, :greek)

  defp py_rstrip(text), do: Regex.replace(~r/[\s\x{1c}-\x{1f}\x{85}]+\z/u, text, "")

  defp ok(text), do: observation(text, false)
  defp error(text), do: observation(text, true)

  defp observation(text, is_error) do
    PyJSON.object(
      content: [PyJSON.object(cache_prompt: false, type: "text", text: text)],
      is_error: is_error,
      kind: @kind
    )
  end
end
