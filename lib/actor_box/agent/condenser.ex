defmodule ActorBox.Agent.Condenser do
  @moduledoc """
  The SDK's condensation: the `View` the agent's messages are made from
  (`View.from_events`), and the `LLMSummarizingCondenser` that keeps it
  small (`RollingCondenser.condense`).

  A view is the conversation's LLM-convertible events with each
  `Condensation` applied as it comes (its forgotten events dropped, its
  summary inserted as a `CondensationSummaryEvent` at its offset); a
  `CondensationRequest` after the last condensation is unhandled.

  The summarizing condenser condenses when a request is unhandled (hard)
  or the view has more than `max_size` events (soft): it forgets a range
  after the first `keep_first` events (never the system prompt), cut at
  places where the view can be changed (`manipulation_indices`: not inside
  a batch of tool calls, between a call and its result, or inside a tool
  loop with thinking blocks), and has its LLM summarize it. When no range
  can be forgotten, a soft requirement goes on with the view as it is and
  a hard one summarizes everything after the system prompt
  (`hard_context_reset`).

  Not ported: the token limit (`max_tokens` and the model's input limit,
  `Reason.TOKENS`, which needs the provider's tokenizer), the view's
  property enforcement (a fallback for bad histories), the
  `PipelineCondenser` and the `AgentResetCondenser`.
  """

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Tools.FileEditor

  @convertible ~w(SystemPromptEvent MessageEvent ActionEvent ObservationEvent AgentErrorEvent UserRejectObservation CondensationSummaryEvent)
  @observations ~w(ObservationEvent AgentErrorEvent UserRejectObservation)
  @preview 500

  @doc """
  `View.from_events` over the active branch: `%{events: [...],
  request?: boolean}`.
  """
  def view(events) do
    Enum.reduce(events, %{events: [], request?: false}, fn event, view ->
      case Object.get(event, "kind") do
        "Condensation" ->
          %{events: apply_condensation(event, view.events), request?: false}

        "CondensationRequest" ->
          %{view | request?: true}

        # The agent's own reactions: its react call is already in view.
        "ReactionEvent" ->
          if Object.get(event, "source") == "agent",
            do: view,
            else: %{view | events: view.events ++ [event]}

        kind when kind in @convertible ->
          %{view | events: view.events ++ [event]}

        _ ->
          view
      end
    end)
  end

  # Condensation.apply: the forgotten events out, then the summary at its
  # offset (when both are set).
  defp apply_condensation(condensation, events) do
    forgotten = MapSet.new(Object.get(condensation, "forgotten_event_ids") || [])
    kept = Enum.reject(events, &MapSet.member?(forgotten, Object.get(&1, "id")))
    summary = Object.get(condensation, "summary")
    offset = Object.get(condensation, "summary_offset")

    if is_binary(summary) and is_integer(offset),
      do: List.insert_at(kept, offset, summary_event(condensation)),
      else: kept
  end

  defp summary_event(condensation) do
    PyJSON.object(
      id: Object.get(condensation, "id") <> "-summary",
      source: Object.get(condensation, "source") || "environment",
      summary: Object.get(condensation, "summary"),
      kind: "CondensationSummaryEvent"
    )
  end

  ## The condenser

  @doc "Whether the agent's condenser (a plaintext dump) handles requests."
  def handles_requests?(condenser),
    do:
      match?(%Object{}, condenser) and Object.get(condenser, "kind") == "LLMSummarizingCondenser"

  @doc """
  The condenser's class name, as the refusals name it.
  """
  def class_name(condenser), do: Object.get(condenser, "kind")

  @doc """
  `condensation_requirement`: `nil`, `:soft` (the view is over
  `max_size`) or `:hard` (an unhandled request).
  """
  def requirement(condenser, view) do
    cond do
      not handles_requests?(condenser) -> nil
      view.request? -> :hard
      length(view.events) > (Object.get(condenser, "max_size") || 240) -> :soft
      true -> nil
    end
  end

  @doc """
  What to summarize (`_get_forgotten_events`, `get_condensation`'s
  checks): `{:ok, forgotten, offset}` or `{:none, reason}`.
  """
  def plan(condenser, view) do
    keep_first = Object.get(condenser, "keep_first") || 2
    max_size = Object.get(condenser, "max_size") || 240
    progress = Object.get(condenser, "minimum_progress") || 0.1
    events = view.events
    size = length(events)

    tails =
      [
        if(view.request?, do: div(size, 2) - keep_first - 1),
        if(size > max_size, do: div(max_size, 2) - keep_first - 1)
      ]
      |> Enum.reject(&is_nil/1)

    from_tail = Enum.min(tails)
    naive_end = size - from_tail

    protected =
      case Enum.find_index(events, &(Object.get(&1, "kind") == "SystemPromptEvent")) do
        nil -> keep_first
        index -> max(keep_first, index + 1)
      end

    indices = manipulation_indices(events)

    with {:ok, start} <- find_next(indices, protected),
         {:ok, stop} <- find_next(indices, naive_end) do
      forgotten = if stop > start, do: Enum.slice(events, start, stop - start), else: []

      cond do
        forgotten != [] and
            Enum.all?(forgotten, &(Object.get(&1, "kind") == "CondensationSummaryEvent")) ->
          {:none, "The selected range contains only previous summaries."}

        forgotten == [] ->
          {:none,
           "Cannot condense 0 events. This typically occurs when a tool loop " <>
             "spans almost the entire view, leaving no valid range for forgetting " <>
             "events. Consider adjusting keep_first or max_size parameters."}

        length(forgotten) < size * progress ->
          {:none, "Cannot apply condensation: events forgotten below minimum progress threshold."}

        true ->
          {:ok, forgotten, start}
      end
    else
      :error -> {:none, "Unable to compute forgotten events"}
    end
  end

  @doc """
  `hard_context_reset`'s range: everything after the system prompt, and
  the offset just after it.
  """
  def reset_plan(view) do
    preserve =
      case Enum.find_index(view.events, &(Object.get(&1, "kind") == "SystemPromptEvent")) do
        nil -> 0
        index -> index + 1
      end

    {Enum.drop(view.events, preserve), preserve}
  end

  defp find_next(indices, threshold) do
    case Enum.filter(indices, &(&1 >= threshold)) do
      [] -> :error
      found -> {:ok, Enum.min(found)}
    end
  end

  @doc """
  `View.manipulation_indices`: the places the view can be cut or added to,
  sorted (every property's indices intersected).
  """
  def manipulation_indices(events) do
    complete = MapSet.new(0..length(events))

    complete
    |> MapSet.difference(batch_inner(events))
    |> MapSet.difference(pending_inner(events))
    |> MapSet.difference(loop_inner(events))
    |> Enum.sort()
  end

  # BatchAtomicityProperty: nothing inside the span of a batch's actions.
  defp batch_inner(events) do
    {inner, _} =
      events
      |> Enum.with_index()
      |> Enum.reduce({MapSet.new(), %{}}, fn {event, index}, {inner, last} ->
        if Object.get(event, "kind") == "ActionEvent" do
          batch = ActorBox.Agent.ToolCalls.batch_id(event)

          inner =
            case Map.get(last, batch) do
              nil -> inner
              previous -> MapSet.union(inner, MapSet.new((previous + 1)..index))
            end

          {inner, Map.put(last, batch, index)}
        else
          {inner, last}
        end
      end)

    inner
  end

  # ToolCallMatchingProperty: nothing while an action waits for its result.
  defp pending_inner(events) do
    outcomes = outcome_actions(events)

    {inner, _} =
      events
      |> Enum.with_index()
      |> Enum.reduce({MapSet.new(), MapSet.new()}, fn {event, index}, {inner, pending} ->
        pending =
          case Object.get(event, "kind") do
            "ActionEvent" ->
              MapSet.put(pending, Object.get(event, "id"))

            kind when kind in @observations ->
              case Map.get(outcomes, Object.get(event, "id")) do
                nil -> pending
                action -> MapSet.delete(pending, action)
              end

            _ ->
              pending
          end

        if MapSet.size(pending) > 0,
          do: {MapSet.put(inner, index + 1), pending},
          else: {inner, pending}
      end)

    inner
  end

  # iter_tool_outcome_candidates: each result's action, by its action_id
  # (when that action has the same tool_call_id), or else the latest
  # unanswered action with the result's tool_call_id.
  defp outcome_actions(events) do
    {map, _, _} =
      Enum.reduce(events, {%{}, %{}, MapSet.new()}, fn event, {map, actions, resolved} ->
        case Object.get(event, "kind") do
          "ActionEvent" ->
            {map, Map.put(actions, Object.get(event, "id"), event), resolved}

          kind when kind in @observations ->
            call_id = Object.get(event, "tool_call_id")

            action =
              case Object.get(event, "action_id") do
                nil ->
                  actions
                  |> Map.values()
                  |> Enum.filter(
                    &(Object.get(&1, "tool_call_id") == call_id and
                        not MapSet.member?(resolved, Object.get(&1, "id")))
                  )
                  |> List.last()
                  |> then(&(&1 && Object.get(&1, "id")))

                id ->
                  case Map.get(actions, id) do
                    nil -> id
                    found -> if Object.get(found, "tool_call_id") == call_id, do: id
                  end
              end

            if action,
              do:
                {Map.put(map, Object.get(event, "id"), action), actions,
                 MapSet.put(resolved, action)},
              else: {map, actions, resolved}

          _ ->
            {map, actions, resolved}
        end
      end)

    map
  end

  @doc """
  The ids of the actions without a result (`get_unmatched_actions`).
  """
  def unmatched_action_ids(events) do
    answered = events |> outcome_actions() |> Map.values() |> MapSet.new()

    for event <- events,
        Object.get(event, "kind") == "ActionEvent",
        not MapSet.member?(answered, Object.get(event, "id")),
        into: MapSet.new(),
        do: Object.get(event, "id")
  end

  # ToolLoopAtomicityProperty: nothing inside a tool loop that starts with
  # an action that has thinking blocks.
  defp loop_inner(events) do
    {inner, _} =
      events
      |> Enum.with_index()
      |> Enum.reduce({MapSet.new(), false}, fn {event, index}, {inner, in_loop} ->
        kind = Object.get(event, "kind")

        cond do
          kind == "ActionEvent" and (Object.get(event, "thinking_blocks") || []) != [] ->
            {inner, true}

          kind == "ActionEvent" or kind in @observations ->
            if in_loop, do: {MapSet.put(inner, index), true}, else: {inner, false}

          true ->
            {inner, false}
        end
      end)

    inner
  end

  ## The summary

  @system File.read!(Path.join(:code.priv_dir(:actor_box), "python/summarizing_system.txt"))
  @truncate_notice "<response clipped><NOTE>Due to the max output limit, only part of the full response has been shown to you.</NOTE>"

  @doc """
  The summary request's messages (`_build_summary_messages`), each event
  given as `str(event)`, cut to `max_length` when set.
  """
  def summary_messages(event_strings, max_length \\ nil) do
    events =
      Enum.map_join(event_strings, "", fn text ->
        text =
          if max_length, do: FileEditor.truncate(text, max_length, @truncate_notice), else: text

        "<EVENT>\n" <> text <> "\n</EVENT>\n\n"
      end)

    [
      %{role: "system", content: [%{type: "text", text: @system, cache_prompt: false}]},
      %{
        role: "user",
        content: [
          %{
            type: "text",
            text: events <> "\nNow summarize the events using the rules above.",
            cache_prompt: false
          }
        ]
      }
    ]
  end

  @doc """
  The `Condensation` for a summary: the forgotten ids in view order (a set
  in Python), the summary, its offset and the response id.
  """
  def condensation(forgotten, summary, offset, response_id) do
    PyJSON.object(
      id: ActorBox.Conversations.EventLog.uuid4(),
      timestamp: ActorBox.Conversations.EventLog.timestamp(),
      source: "environment",
      forgotten_event_ids: Enum.map(forgotten, &Object.get(&1, "id")),
      summary: summary,
      summary_offset: offset,
      llm_response_id: response_id,
      kind: "Condensation"
    )
  end

  @doc "A `CondensationRequest`."
  def request do
    PyJSON.object(
      id: ActorBox.Conversations.EventLog.uuid4(),
      timestamp: ActorBox.Conversations.EventLog.timestamp(),
      source: "environment",
      kind: "CondensationRequest"
    )
  end

  ## str(event)

  @doc """
  `str(event)` for a view event; `message` gives the event's LLM message
  (`to_llm_message`, as the agent sends it): `%{role:, content:}`.
  """
  def event_string(event, message) do
    kind = Object.get(event, "kind")
    base = "#{kind} (#{Object.get(event, "source")})"

    case kind do
      "MessageEvent" ->
        %{role: role, content: content} = message.(event)

        case text_parts(content) do
          [] ->
            "#{base}\n  #{role}: [no text content]"

          parts ->
            preview = cut(Enum.join(parts, " "), @preview - 3)
            skills = Object.get(event, "activated_skills") || []
            thinking = Object.get(event, "llm_message") |> Object.get("thinking_blocks") || []
            skill_info = if skills != [], do: " [Skills: #{Enum.join(skills, ", ")}]", else: ""

            thinking_info =
              if thinking != [], do: " [Thinking blocks: #{length(thinking)}]", else: ""

            "#{base}\n  #{role}: #{preview}#{skill_info}#{thinking_info}"
        end

      "SystemPromptEvent" ->
        text = Object.get(Object.get(event, "system_prompt"), "text") || ""
        tools = length(Object.get(event, "tools") || [])

        context =
          case Object.get(event, "dynamic_context") do
            %Object{} = dynamic ->
              "\n  Dynamic Context: #{FileEditor.cp_length(Object.get(dynamic, "text") || "")} chars"

            _ ->
              ""
          end

        "#{base}\n  System: #{preview(text)}\n  Tools: #{tools} available#{context}"

      "ActionEvent" ->
        thought =
          Enum.map_join(Object.get(event, "thought") || [], " ", &(Object.get(&1, "text") || ""))

        case Object.get(event, "action") do
          %Object{} = action ->
            "#{base}\n  Thought: #{preview(thought)}\n  Action: #{Object.get(action, "kind")}"

          _ ->
            call = Object.get(event, "tool_call") || %Object{}

            "#{base}\n  Thought: #{preview(thought)}\n  Action: (not executed)\n  Call: #{Object.get(call, "name")}:#{Object.get(call, "id")}"
        end

      "ObservationEvent" ->
        %{content: content} = message.(event)

        "#{base}\n  Tool: #{Object.get(event, "tool_name")}\n  Result: #{preview(Enum.join(text_parts(content)))}"

      "UserRejectObservation" ->
        "#{base}\n  Tool: #{Object.get(event, "tool_name")}\n  Reason: #{preview(Object.get(event, "rejection_reason") || "")}"

      "AgentErrorEvent" ->
        "#{base}\n  Error: #{preview(Object.get(event, "error") || "")}"

      "ReactionEvent" ->
        verb = if Object.get(event, "removed") == true, do: "removed", else: "reacted"

        "#{base}: #{verb} :#{Object.get(event, "emoji")}: on #{Object.get(event, "target_event_id")}"

      "CondensationSummaryEvent" ->
        # LLMConvertibleEvent.__str__: the role and the text.
        "#{base}\n  user: #{cut(Object.get(event, "summary") || "", @preview - 3)}"

      _ ->
        base
    end
  end

  defp text_parts(content) do
    for part <- content, part[:type] in ["text", "image"] do
      if part[:type] == "image",
        do: "[Image: #{length(part[:image_urls] || [])} URLs]",
        else: part[:text] || ""
    end
  end

  # `text[:N] + "..."` past N code points.
  defp preview(text) do
    if FileEditor.cp_length(text) > @preview,
      do: FileEditor.cp_slice(text, 0, @preview) <> "...",
      else: text
  end

  # `text[: N - 3] + "..."` past N.
  defp cut(text, keep) do
    if FileEditor.cp_length(text) > @preview,
      do: FileEditor.cp_slice(text, 0, keep) <> "...",
      else: text
  end
end
