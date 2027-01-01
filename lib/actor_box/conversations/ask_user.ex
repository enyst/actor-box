defmodule ActorBox.Conversations.AskUser do
  @moduledoc """
  The agent's `ask_user` questions (SDK `event/ask_user.py`).

  A question is the agent's `ask_user` call; its successful observation
  says it was shown. It is pending until a message of the user's own
  (a user message without a `sender`) comes after it, or a user message
  right after an `AskUserAnswerEvent` (the one a tap saves). Read from the
  event log, newest first, only as far as the question or the user's
  latest message.
  """

  alias ActorBox.Conversations.EventLog
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model

  @tool "ask_user"
  @header "[Answer to your question"

  @doc "The tool's name."
  def tool, do: @tool

  @doc """
  `find_pending_ask_back` over the active branch of the conversation at
  `conv_dir` (its `state`): `%{ask_id, question, labels, recommended,
  asked_at, for_conversation}`, or nil.
  """
  def pending(conv_dir, state) do
    conv_dir
    |> EventLog.walk_back(
      Model.get(state, "leaf_event_id"),
      Model.get(state, "head_is_empty") == true
    )
    |> find_back()
  end

  @doc false
  def find_back(events) do
    events
    |> Enum.reduce_while({nil, false}, fn event, {asked, message_after} ->
      kind = Object.get(event, "kind")

      cond do
        asked != nil ->
          if kind == "ActionEvent" and Object.get(event, "id") == asked,
            do: {:halt, {:found, as_pending(event)}},
            else: {:cont, {asked, message_after}}

        from_user?(event) ->
          {:halt, {:found, nil}}

        kind == "AskUserAnswerEvent" and message_after ->
          {:halt, {:found, nil}}

        kind == "ObservationEvent" and Object.get(event, "tool_name") == @tool and
            not error?(event) ->
          {:cont, {Object.get(event, "action_id"), message_after}}

        kind == "MessageEvent" and Object.get(event, "source") == "user" ->
          {:cont, {asked, true}}

        true ->
          {:cont, {asked, message_after}}
      end
    end)
    |> case do
      {:found, pending} -> pending
      _ -> nil
    end
  end

  defp error?(event) do
    case Object.get(event, "observation") do
      %Object{} = observation -> Object.get(observation, "is_error") == true
      _ -> false
    end
  end

  # is_from_user: a user message with no sender.
  defp from_user?(event) do
    Object.get(event, "kind") == "MessageEvent" and Object.get(event, "source") == "user" and
      Object.get(event, "sender") == nil
  end

  # _as_pending: the call's fields read as data.
  defp as_pending(event) do
    case Object.get(event, "action") do
      %Object{} = action ->
        question = Object.get(action, "question")

        if is_binary(question) do
          labels =
            for option <- List.wrap(Object.get(action, "options")) do
              case option do
                %Object{} -> to_string(Object.get(option, "label") || "")
                other -> to_string(other)
              end
            end

          # bool is an int in Python.
          recommended =
            case Object.get(action, "recommended") do
              true -> 1
              false -> 0
              other -> other
            end

          recommended =
            if is_integer(recommended) and recommended >= 0 and recommended < length(labels),
              do: recommended,
              else: nil

          for_conversation = Object.get(action, "for_conversation")

          %{
            ask_id: Object.get(event, "id"),
            question: question,
            labels: labels,
            recommended: recommended,
            asked_at: Object.get(event, "timestamp"),
            for_conversation:
              if(is_binary(for_conversation) and String.trim(for_conversation) != "",
                do: for_conversation
              )
          }
        end

      _ ->
        nil
    end
  end

  @doc "`answer_message_text`: the message the agent reads for a tap."
  def answer_text(pending, option_index, text) do
    lines = [~s(#{@header}: "#{pending.question}"])]

    lines =
      if option_index != nil,
        do: lines ++ ["Option #{option_index + 1}: #{Enum.at(pending.labels, option_index)}"],
        else: lines

    words = if is_binary(text), do: ActorBox.Settings.Validators.py_strip(text), else: ""
    lines = if words != "", do: lines ++ [words], else: lines
    Enum.join(lines, "\n")
  end

  @doc "AskUserAnswerEvent's validator error, as `str(ValidationError)`."
  def no_answer_error(ask_id) do
    ActorBox.PyErrors.validation_error("AskUserAnswerEvent", [
      %{
        loc: [],
        type: "value_error",
        msg: "Value error, An answer picks an option, gives text, or both.",
        input:
          ActorBox.PyJSON.object(ask_id: ask_id, option_index: nil, option_label: nil, text: nil)
      }
    ])
  end
end
