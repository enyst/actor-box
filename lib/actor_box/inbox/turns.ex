defmodule ActorBox.Inbox.Turns do
  @moduledoc """
  What a conversation's events say about its turns (`conversation_turns.py`'s
  `TurnTracker`), without acting on it: `observe/2` takes each event in
  order and returns the signals it means, with the tracker's new state.

  Signals:

    * `{:turn_started, by_user}`: a message started a new turn (`by_user`
      false when another conversation sent it);
    * `{:turn_ended, ended}`: a run the tracker saw finished; `ended` holds
      `turn` ("finished"), `ask`, `score`, `text`, `sender` and `judged`
      (what the resolution judge reads);
    * `{:user_wrote, text}`: the user (not another conversation) wrote;
    * `{:turn_stopped, stopped}`: a run stopped on the user (`status` one
      of the held statuses, `text` what it waits on, `sender`,
      `sender_known`), told once per stop.

  Reactions, `ask_user` cards and pull requests opened are not ported.
  """

  alias ActorBox.Conversations.AutoTitle
  alias ActorBox.Conversations.Goal
  alias ActorBox.PyJSON.Object

  @actions_kept 20
  @action_summary_max 300
  @ask_max 200

  # HELD_FOR_USER_STATUSES
  @held ~w(waiting_for_confirmation paused error stuck)

  # ANSWER_HEADER_PREFIX
  @answer_header "[Answer to your question"

  # project_prompts.AWARENESS_PREFIXES: copies a coordinator gets for its
  # awareness, which start no turn.
  @awareness [
    "[Message from the user in ",
    "[Reaction from the user in ",
    "[Reply in ",
    "[Paused by the user: "
  ]

  defstruct request: nil,
            actions: [],
            last_text: nil,
            last_score: nil,
            seen_agent_output: false,
            sender: nil,
            known: false,
            open: false,
            reported_hold: nil,
            last_action: nil,
            last_error: nil

  def new, do: %__MODULE__{}

  @doc "`ask_line`: the last paragraph of `text`, on one line, at most 200 characters."
  def ask_line(nil), do: nil

  def ask_line(text) do
    if String.trim(text) == "" do
      nil
    else
      paragraphs =
        text |> String.trim() |> String.split("\n\n") |> Enum.reject(&(String.trim(&1) == ""))

      line = paragraphs |> List.last() |> String.split() |> Enum.join(" ")

      if String.length(line) > @ask_max,
        do: "…" <> (line |> String.slice(-(@ask_max - 1), @ask_max - 1) |> String.trim_leading()),
        else: line
    end
  end

  @doc "The statuses in which a conversation waits on the user."
  def held_statuses, do: @held

  @doc """
  `starts_turn`: a user message that is not a `/goal` nudge nor a copy
  saved for a coordinator's awareness.
  """
  def starts_turn?(%Object{} = event) do
    Object.get(event, "kind") == "MessageEvent" and Object.get(event, "source") == "user" and
      Object.get(event, "sender") != Goal.sender() and not awareness_note?(event)
  end

  defp awareness_note?(event) do
    sender = Object.get(event, "sender")

    if is_binary(sender) and String.starts_with?(sender, "conversation:") do
      case event |> Object.get("llm_message") |> Object.get("content") do
        [%Object{} = first | _] ->
          Object.get(first, "type") == "text" and
            String.starts_with?(Object.get(first, "text") || "", @awareness)

        _ ->
          false
      end
    else
      false
    end
  end

  @doc "`extract_message_text` of a message event."
  def text(%Object{} = event), do: AutoTitle.message_text(Object.get(event, "llm_message"))

  @doc "What `event` means for the current turn: `{signals, tracker}`."
  def observe(%__MODULE__{} = t, %Object{} = event) do
    case Object.get(event, "kind") do
      "MessageEvent" -> message(t, event)
      "ActionEvent" -> {[], action(t, event)}
      "ConversationStateUpdateEvent" -> state(t, event)
      "ConversationErrorEvent" -> {[], error(t, event)}
      _ -> {[], t}
    end
  end

  defp message(t, event) do
    source = Object.get(event, "source")

    cond do
      source == "user" and not starts_turn?(event) ->
        {[], t}

      source == "agent" ->
        {[], agent_output(t, text(event), event)}

      source != "user" ->
        {[], t}

      true ->
        sender = Object.get(event, "sender")
        text = text(event) || ""

        t = %{
          reset(t)
          | sender: sender,
            known: true,
            request: text(event),
            actions: [],
            open: true,
            reported_hold: nil,
            last_action: nil,
            last_error: nil
        }

        # The user's answer passed on by the coordinator answers the user's
        # question; anything else another conversation says does not.
        by_user = sender == nil or String.starts_with?(text, @answer_header)

        wrote =
          if sender == nil and text != "", do: [{:user_wrote, text}], else: []

        {[{:turn_started, by_user} | wrote], t}
    end
  end

  defp action(t, event) do
    action = Object.get(event, "action")

    cond do
      Object.get(event, "source") != "agent" ->
        t

      match?(%Object{}, action) and Object.get(action, "kind") == "FinishAction" ->
        agent_output(t, Object.get(action, "message"), event)

      true ->
        line = describe(event)

        %{
          t
          | actions: Enum.take(t.actions ++ [line], -@actions_kept),
            open: true,
            last_action: line
        }
    end
  end

  @doc "`describe_action`: the tool and its summary, at most 300 characters."
  def describe(event) do
    summary = String.trim(Object.get(event, "summary") || "")
    tool = Object.get(event, "tool_name")
    line = if summary != "", do: "#{tool}: #{summary}", else: tool
    String.slice(line, 0, @action_summary_max)
  end

  defp error(t, event) do
    line = "#{Object.get(event, "code")}: #{Object.get(event, "detail")}"
    %{t | last_error: String.slice(line, 0, @action_summary_max)}
  end

  defp state(t, event) do
    status = status(event)

    cond do
      # Resumed: a later stop in the same turn is news again.
      status == "running" -> {[], %{t | reported_hold: nil}}
      status in @held -> stopped(t, status)
      true -> finished(t, status)
    end
  end

  # Told once per stop, and only for a turn that may stop.
  defp stopped(t, status) do
    if not t.open or t.reported_hold == status do
      {[], t}
    else
      text =
        case status do
          "waiting_for_confirmation" -> t.last_action
          "error" -> t.last_error || t.last_text
          _ -> t.last_text
        end

      stopped = %{status: status, text: text, sender: t.sender, sender_known: t.known}
      {[{:turn_stopped, stopped}], %{t | reported_hold: status}}
    end
  end

  defp finished(t, status) do
    if status == "finished" and t.seen_agent_output do
      ended = %{
        turn: "finished",
        ask: nil,
        score: t.last_score,
        text: t.last_text,
        sender: t.sender,
        sender_known: t.known,
        judged: %{request: t.request, reply: t.last_text, actions: t.actions}
      }

      {[{:turn_ended, ended}], %{reset(t) | open: false, reported_hold: nil}}
    else
      {[], t}
    end
  end

  defp status(event) do
    value = Object.get(event, "value")

    status =
      case Object.get(event, "key") do
        "execution_status" -> value
        "full_state" when is_struct(value, Object) -> Object.get(value, "execution_status")
        _ -> nil
      end

    if is_binary(status), do: status, else: nil
  end

  defp agent_output(t, text, event) do
    score =
      case Object.get(event, "critic_result") do
        %Object{} = critic -> Object.get(critic, "score")
        _ -> t.last_score
      end

    %{
      t
      | seen_agent_output: true,
        open: true,
        last_text: if(text not in [nil, ""], do: text, else: t.last_text),
        last_score: score
    }
  end

  defp reset(t), do: %{t | last_text: nil, last_score: nil, seen_agent_output: false}
end
