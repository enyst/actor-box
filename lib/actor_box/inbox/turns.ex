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
      (what the resolution judge reads).

  The project-only signals (a user's message, reaction or card answer
  relayed to a coordinator, a stop on the user, pull requests opened) and
  `ask_user` cards come with Projects.
  """

  alias ActorBox.Conversations.AutoTitle
  alias ActorBox.Conversations.Goal
  alias ActorBox.PyJSON.Object

  @actions_kept 20
  @action_summary_max 300
  @ask_max 200

  defstruct request: nil,
            actions: [],
            last_text: nil,
            last_score: nil,
            seen_agent_output: false,
            sender: nil,
            known: false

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

  @doc "`starts_turn`: a user message that is not a `/goal` nudge."
  def starts_turn?(%Object{} = event) do
    Object.get(event, "kind") == "MessageEvent" and Object.get(event, "source") == "user" and
      Object.get(event, "sender") != Goal.sender()
  end

  @doc "`extract_message_text` of a message event."
  def text(%Object{} = event), do: AutoTitle.message_text(Object.get(event, "llm_message"))

  @doc "What `event` means for the current turn: `{signals, tracker}`."
  def observe(%__MODULE__{} = t, %Object{} = event) do
    case Object.get(event, "kind") do
      "MessageEvent" -> message(t, event)
      "ActionEvent" -> {[], action(t, event)}
      "ConversationStateUpdateEvent" -> state(t, event)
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

        t = %{
          reset(t)
          | sender: sender,
            known: true,
            request: text(event),
            actions: []
        }

        {[{:turn_started, sender == nil}], t}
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
        summary = String.trim(Object.get(event, "summary") || "")
        tool = Object.get(event, "tool_name")
        line = if summary != "", do: "#{tool}: #{summary}", else: tool
        line = String.slice(line, 0, @action_summary_max)
        %{t | actions: Enum.take(t.actions ++ [line], -@actions_kept)}
    end
  end

  defp state(t, event) do
    if status(event) == "finished" and t.seen_agent_output do
      ended = %{
        turn: "finished",
        ask: nil,
        score: t.last_score,
        text: t.last_text,
        sender: t.sender,
        sender_known: t.known,
        judged: %{request: t.request, reply: t.last_text, actions: t.actions}
      }

      {[{:turn_ended, ended}], reset(t)}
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
        last_text: if(text not in [nil, ""], do: text, else: t.last_text),
        last_score: score
    }
  end

  defp reset(t), do: %{t | last_text: nil, last_score: nil, seen_agent_output: false}
end
