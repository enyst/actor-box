defmodule ActorBox.Inbox do
  @moduledoc """
  The inbox (`inbox_router.py`, `conversation_attention.py` and
  `AttentionService`): what each conversation needs from the user, read
  from the tags the server keeps on it while the `inbox` experimental
  feature is on (`turn`, `ask`, `resolved`, `resolvenote`; written after
  each turn by `ActorBox.Inbox.Outcome`).

  - `GET /api/inbox?group=&page_id=&limit=`: every conversation counted by
    group (`needs_you`, `working`, `idle`, `resolved`), and one group's
    page, newest-updated first. One pass over the catalog; no event log is
    read.
  - `POST /api/inbox/{id}/resolve`, `/reopen`: the user's resolve
    (`resolved=user`, replacing an automatic one and its note), or its
    removal. Idempotent; 204.

  Every route answers 404 while the feature is off.
  """

  alias ActorBox.Conversations.{API, Lifecycle}
  alias ActorBox.{PyDatetime, PyJSON, Requests}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.{Experimental, Model, Store, Validators}

  @off "The inbox is off; turn on the 'inbox' experimental feature"
  @groups ~w(needs_you working idle resolved)
  # What datetime.fromisoformat reads (a date, then a time and a zone).
  @isoformat ~r/^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(:\d{2}(\.\d{1,6})?)?(Z|[+-]\d{2}:\d{2})?$/
  @attention_by_status %{
    "waiting_for_confirmation" => "needs_you",
    "paused" => "needs_you",
    "error" => "needs_you",
    "stuck" => "needs_you",
    "running" => "working",
    "finished" => "idle",
    "idle" => "idle"
  }

  @doc "The tags the server keeps (`BOARD_TAG_KEYS`)."
  def board_tags, do: ~w(resolved resolvenote turn ask)

  @doc """
  `feature_enabled_now("inbox", ...)`: the host's switch in a runtime, else
  the saved one; a settings file that cannot be read counts as off.
  """
  def enabled? do
    case Experimental.host_features() do
      %{} = host ->
        Map.get(host, "inbox", false) == true

      nil ->
        case Store.experimental_features(
               Store.new(Store.default_dir(), ActorBox.Conversations.Store.cipher())
             ) do
          %{} = switches -> Map.get(switches, "inbox") == true
          _ -> false
        end
    end
  end

  ## Attention (conversation_attention.py)

  @doc "`resolved_by`: \"user\", \"auto\" or nil."
  def resolved_by(tags), do: in_or_nil(Object.get(tags, "resolved"), ~w(user auto))

  @doc "`turn_outcome`: \"asking\", \"finished\" or nil."
  def turn_outcome(tags), do: in_or_nil(Object.get(tags, "turn"), ~w(asking finished))

  @doc "`resolve_note`: while `resolved` is auto."
  def resolve_note(tags) do
    if resolved_by(tags) == "auto", do: blank_nil(Object.get(tags, "resolvenote"))
  end

  @doc "`open_question`: while `turn` is asking."
  def open_question(tags) do
    if turn_outcome(tags) == "asking", do: blank_nil(Object.get(tags, "ask"))
  end

  @doc "`attention_of`."
  def attention_of(status, tags) do
    attention = Map.get(@attention_by_status, status, "idle")

    cond do
      attention in ["needs_you", "working"] -> attention
      resolved_by(tags) != nil -> "resolved"
      status == "finished" and turn_outcome(tags) == "asking" -> "asking"
      true -> attention
    end
  end

  @doc "`inbox_group`: `asking` shows under `needs_you`."
  def group("asking"), do: "needs_you"
  def group(attention), do: attention

  defp in_or_nil(value, allowed), do: if(value in allowed, do: value, else: nil)
  defp blank_nil(value) when value in [nil, ""], do: nil
  defp blank_nil(value), do: value

  ## Routes

  @doc "`get_inbox`."
  def get(query_string) do
    query = API.query(query_string)

    with :ok <- require_on(),
         {:ok, %{"group" => group, "limit" => limit}} <-
           API.collect([
             {"group", API.enum_param(query, "group", @groups, nil)},
             {"limit", API.int_param(query, "limit", 20)}
           ])
           |> unwrap(),
         {:ok, after_key} <- page_id(API.last(query, "page_id")) do
      {_dir, _cipher, catalog} = API.cataloged()

      rows =
        for id <- catalog.order,
            record = catalog.records[id],
            record.status != "deleting" do
          tags = Model.get(record.stored, "tags") || %Object{}
          {record.stored, record.status, attention_of(record.status, tags), tags}
        end

      counts =
        Enum.reduce(rows, Map.new(@groups, &{&1, 0}), fn {_, _, attention, _}, counts ->
          Map.update!(counts, group(attention), &(&1 + 1))
        end)

      members =
        rows
        |> Enum.filter(fn {_, _, attention, _} -> group(attention) == group end)
        |> Enum.map(fn {stored, status, attention, tags} ->
          item(stored, status, attention, tags)
        end)
        |> Enum.sort_by(& &1.order, :desc)

      members = if after_key, do: Enum.filter(members, &(&1.order < after_key)), else: members
      page = Enum.take(members, limit)

      next =
        if length(members) > limit do
          last = List.last(page)
          "#{last.updated_iso}~#{last.hex}"
        end

      {:json, 200,
       PyJSON.object(
         counts: PyJSON.object(for(g <- @groups, do: {g, counts[g]})),
         group: group,
         items: Enum.map(page, & &1.json),
         next_page_id: next
       )}
    end
  end

  defp unwrap({:ok, params}), do: {:ok, params}
  defp unwrap({:error, response}), do: response

  defp item(stored, status, attention, tags) do
    updated = Model.get(stored, "updated_at")
    hex = stored |> Model.get("id") |> to_string() |> String.replace("-", "")

    %{
      order: {PyDatetime.sort_key(updated), hex},
      # datetime.isoformat(): a UTC time ends in +00:00.
      updated_iso: String.replace_suffix(updated, "Z", "+00:00"),
      hex: hex,
      json:
        PyJSON.object(
          conversation_id: hex,
          title: Model.get(stored, "title"),
          execution_status: status,
          attention: attention,
          ask: open_question(tags),
          resolved: resolved_by(tags),
          resolve_note: resolve_note(tags),
          project_id: blank_nil(Object.get(tags, "project")),
          parent_conversation_id: parent(Model.get(stored, "parent_conversation_id")),
          tags: tags,
          created_at: Model.get(stored, "created_at"),
          updated_at: updated
        )
    }
  end

  defp parent(nil), do: nil
  defp parent(id), do: id |> to_string() |> String.replace("-", "")

  # _parse_page_id: "<isoformat>~<hex>"; anything else is 422.
  defp page_id(nil), do: {:ok, nil}
  defp page_id(""), do: {:ok, nil}

  defp page_id(raw) do
    {stamp, hex} =
      case String.split(raw, "~") do
        [_] -> {"", raw}
        parts -> {parts |> Enum.drop(-1) |> Enum.join("~"), List.last(parts)}
      end

    with true <- Regex.match?(@isoformat, stamp),
         {:ok, hex} <- Model.parse_uuid(hex) do
      {:ok, {PyDatetime.sort_key(stamp), hex}}
    else
      _ -> {:json, 422, PyJSON.object(detail: "Invalid page_id: #{Validators.py_repr(raw)}")}
    end
  end

  @doc "`resolve_conversation` / `reopen_conversation`."
  def set(conversation_id, resolved) do
    with :ok <- require_on(),
         {:ok, hex} <- conversation_id |> API.uuid(["path", "conversation_id"]) |> path_ok() do
      case set_resolved(hex, resolved, "user") do
        {:ok, _tags} -> {:empty, 204}
        :not_found -> {:json, 404, PyJSON.object(detail: "Conversation not found")}
        response -> response
      end
    end
  end

  defp path_ok({:ok, hex}), do: {:ok, hex}
  defp path_ok({:error, errors}), do: Requests.unprocessable(errors)

  @doc """
  `AttentionService.set_resolved`: the user's resolve (`by` "user") sets
  `resolved=user`; the agent's ("agent") `resolved=auto` with the note
  `agent`, never over the user's. Otherwise the auto note goes too.
  Returns `{:ok, tags}`, `:not_found` or a response.
  """
  def set_resolved(hex, resolved, by) do
    Lifecycle.change_tags(hex, fn current ->
      if resolved and by == "agent" and Object.get(current, "resolved") == "user" do
        {:keep, current}
      else
        tags = current |> Object.delete("resolvenote") |> Object.delete("resolved")

        tags =
          cond do
            resolved and by == "agent" ->
              tags |> Object.put("resolved", "auto") |> Object.put("resolvenote", "agent")

            resolved ->
              Object.put(tags, "resolved", "user")

            true ->
              tags
          end

        if Lifecycle.py_equal(tags, current), do: {:keep, current}, else: {:write, tags, tags}
      end
    end)
  end

  defp require_on, do: if(enabled?(), do: :ok, else: {:json, 404, PyJSON.object(detail: @off)})
end
