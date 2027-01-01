defmodule ActorBox.Conversations.Reactions do
  @moduledoc """
  Emoji reactions on messages (SDK `event/reaction.py`,
  `LocalConversation.react`, the `react`/`unreact` tools).

  A user's reaction is a `ReactionEvent` the agent reads on its next turn
  as one line with the end of the message; the agent's own stay out of
  what it sees. A user's reaction that comes while tool calls wait for
  their results (a confirmation) is held back, in memory, and saved once
  every call is answered, so it never sits between a call and its result.
  """

  alias ActorBox.Agent.ToolCalls
  alias ActorBox.Conversations.EventLog
  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.{Model, Validators}

  @ending_max 500
  @clipped "<clipped message start, if you need it find the message with the ending below>"
  @glyphs %{
    "eyes" => "👀",
    "+1" => "👍",
    "white_check_mark" => "✅",
    "tada" => "🎉",
    "thinking_face" => "🤔",
    "heart" => "❤️"
  }
  @observations ~w(ObservationEvent UserRejectObservation AgentErrorEvent)

  @doc "The tools' names."
  def tools, do: ~w(react unreact)

  ## Finding the message

  @doc "`is_reactable`: a message, or the agent's `finish`."
  def reactable?(event) do
    case Object.get(event, "kind") do
      "MessageEvent" ->
        true

      "ActionEvent" ->
        Object.get(event, "source") == "agent" and Object.get(event, "tool_name") == "finish"

      _ ->
        false
    end
  end

  @doc """
  `find_reaction_target` over events newest first: `{:ok, event}` or
  `{:error, message}` (its ValueError).
  """
  def find_target(newest_first, target_id, source) do
    wanted = if source == "agent", do: "user", else: "agent"

    found =
      Enum.find(newest_first, fn event ->
        if target_id == nil,
          do: reactable?(event) and Object.get(event, "source") == wanted,
          else: Object.get(event, "id") == target_id
      end)

    cond do
      found == nil and target_id == nil -> {:error, "There is no #{wanted} message to react to."}
      found == nil -> {:error, "No message with id #{target_id}."}
      not reactable?(found) -> {:error, "Event #{target_id} is not a message."}
      true -> {:ok, found}
    end
  end

  @doc """
  `message_text`: a message's text as the user sees it, after its latest
  edit (a `MessageEditEvent` on the active branch, newest first, which
  always comes after the message), else as written.
  """
  def message_text(newest_first, message) do
    id = Object.get(message, "id")

    Enum.reduce_while(newest_first, nil, fn event, nil ->
      cond do
        Object.get(event, "id") == id ->
          {:halt, nil}

        Object.get(event, "kind") == "MessageEditEvent" and
            Object.get(event, "target_event_id") == id ->
          {:halt, Object.get(event, "text")}

        true ->
          {:cont, nil}
      end
    end) || written_text(message)
  end

  @doc "`_written_text`: a message's text as written."
  def written_text(event) do
    case Object.get(event, "kind") do
      "MessageEvent" ->
        (Object.get(Object.get(event, "llm_message"), "content") || [])
        |> Enum.filter(&(Object.get(&1, "type") == "text"))
        |> Enum.map_join("\n", &Object.get(&1, "text"))

      "ActionEvent" ->
        case Object.get(event, "action") do
          %Object{} = action ->
            if Object.get(action, "kind") == "FinishAction",
              do: Object.get(action, "message") || "",
              else: ""

          _ ->
            ""
        end

      _ ->
        ""
    end
  end

  @doc "`reaction_target_text`: the text's end (500 characters) and whether it was cut."
  def text_ending(text) do
    text = Validators.py_strip(text)
    # Characters are code points, as Python counts them.
    points = String.to_charlist(text)

    if length(points) <= @ending_max,
      do: {text, false},
      else: {points |> Enum.take(-@ending_max) |> List.to_string(), true}
  end

  ## What the agent sees

  @doc "`ReactionEvent.to_llm_message`'s text."
  def llm_text(event) do
    who = if Object.get(event, "source") == "user", do: "The user", else: "You"
    ending = Object.get(event, "target_text_ending")
    which = if ending == nil, do: "a message.", else: "this message:"
    glyph = Map.fetch!(@glyphs, Object.get(event, "emoji"))

    line =
      if Object.get(event, "removed") == true,
        do: "[#{who} took back the #{glyph} reaction on #{which}]",
        else: "[#{who} reacted #{glyph} to #{which}]"

    cond do
      ending == nil -> line
      Object.get(event, "target_text_clipped") == true -> "#{line}\n#{@clipped}\n#{ending}"
      true -> "#{line}\n#{ending}"
    end
  end

  ## Waiting tool calls

  @doc """
  `ConversationState.waiting_actions`: whether tool calls of the agent's
  latest batch still wait for their results. Reads back only through that
  batch.
  """
  def waiting?(conv_dir, state) do
    batch =
      conv_dir
      |> EventLog.walk_back(
        Model.get(state, "leaf_event_id"),
        Model.get(state, "head_is_empty") == true
      )
      |> Enum.reduce_while({nil, []}, fn event, {batch, events} ->
        kind = Object.get(event, "kind")

        cond do
          kind == "ActionEvent" and batch == nil ->
            {:cont, {ToolCalls.batch_id(event), [event | events]}}

          kind == "ActionEvent" and ToolCalls.batch_id(event) != batch ->
            {:halt, {batch, events}}

          batch != nil and kind in ["ObservationEvent", "UserRejectObservation"] ->
            {:halt, {batch, events}}

          kind == "MessageEvent" and (batch != nil or Object.get(event, "source") == "agent") ->
            {:halt, {batch, events}}

          true ->
            {:cont, {batch, [event | events]}}
        end
      end)
      |> elem(1)

    ToolCalls.unmatched(batch) != []
  end

  ## The user's reaction

  @doc """
  `LocalConversation.react` under the state lock, for the conversation at
  `conv_dir` with `state`: `{:save, event}` (to log now), `{:held, event}`
  (no parent yet, saved once the waiting calls are answered) or
  `{:error, message}`.
  """
  def user_reaction(conv_dir, state, emoji, target_id, removed) do
    leaf = Model.get(state, "leaf_event_id")
    empty = Model.get(state, "head_is_empty") == true

    with {:ok, target} <-
           find_target(EventLog.walk_back(conv_dir, leaf, empty, target_id), target_id, "user") do
      {ending, clipped} =
        conv_dir
        |> EventLog.walk_back(leaf, empty, Object.get(target, "id"))
        |> message_text(target)
        |> text_ending()

      event =
        PyJSON.object(
          id: EventLog.uuid4(),
          timestamp: EventLog.timestamp(),
          source: "user",
          target_event_id: Object.get(target, "id"),
          emoji: emoji,
          removed: removed,
          target_text_ending: ending,
          target_text_clipped: clipped,
          kind: "ReactionEvent"
        )

      if waiting?(conv_dir, state) do
        EventLog.hold_reaction(conv_dir, event)
        {:held, event}
      else
        {:save, event}
      end
    end
  end

  @doc """
  `_flush_pending_reactions` after `written` was logged: the reactions
  held back, restamped, once `written` is a result and no call waits; [].
  """
  def due(conv_dir, state, written) do
    with true <- Object.get(written, "kind") in @observations,
         [_ | _] <- EventLog.held_reactions(conv_dir),
         false <- waiting?(conv_dir, state) do
      conv_dir
      |> EventLog.take_reactions()
      |> Enum.map(&Object.put(&1, "timestamp", EventLog.timestamp()))
    else
      _ -> []
    end
  end

  ## The agent's tools

  @doc """
  `ReactionExecutor`: the observation of a `react`/`unreact` call, found
  in the conversation at `conv_dir` (`state`): by id in what the agent
  sees (`view_fun.()`, read only then), else the user's latest message on the active branch.
  """
  def run(name, action, conv_dir, state, view_fun) do
    removed = name == "unreact"
    emoji = Object.get(action, "emoji")

    message_id =
      case Object.get(action, "message_id") do
        id when is_binary(id) ->
          if Validators.py_strip(id) == "", do: nil, else: Validators.py_strip(id)

        _ ->
          nil
      end

    events =
      if message_id == nil,
        do:
          EventLog.walk_back(
            conv_dir,
            Model.get(state, "leaf_event_id"),
            Model.get(state, "head_is_empty") == true
          ),
        else: Enum.reverse(view_fun.())

    case find_target(events, message_id, "agent") do
      {:ok, target} ->
        PyJSON.object(
          content: [text("#{if removed, do: "Removed", else: "Reacted"} :#{emoji}:.")],
          is_error: false,
          target_event_id: Object.get(target, "id"),
          emoji: emoji,
          removed: removed,
          kind: "ReactionObservation"
        )

      {:error, message} ->
        PyJSON.object(
          content: [text(message)],
          # Saved without its None fields.
          is_error: true,
          removed: false,
          kind: "ReactionObservation"
        )
    end
  end

  @doc "The event as the route answers it: `parent_id` after `source` (nil while held)."
  def with_parent(%Object{pairs: pairs} = event, parent) do
    {head, tail} = Enum.split_while(pairs, fn {key, _} -> key != "target_event_id" end)
    %{event | pairs: head ++ [{"parent_id", parent}] ++ tail}
  end

  @doc "`ReactionObservation.follow_up_events`: the agent's `ReactionEvent`, or none."
  def follow_up(%Object{} = observation) do
    if Object.get(observation, "kind") == "ReactionObservation" and
         Object.get(observation, "is_error") != true and
         Object.get(observation, "target_event_id") != nil and
         Object.get(observation, "emoji") != nil do
      [
        PyJSON.object(
          id: EventLog.uuid4(),
          timestamp: EventLog.timestamp(),
          source: "agent",
          target_event_id: Object.get(observation, "target_event_id"),
          emoji: Object.get(observation, "emoji"),
          removed: Object.get(observation, "removed") == true,
          target_text_clipped: false,
          kind: "ReactionEvent"
        )
      ]
    else
      []
    end
  end

  def follow_up(_), do: []

  defp text(value), do: PyJSON.object(cache_prompt: false, type: "text", text: value)
end
