defmodule ActorBox.Agent.StuckDetector do
  @moduledoc """
  The SDK's `StuckDetector` (`conversation/stuck_detector.py`), which the
  run loop asks before each step when the conversation has
  `stuck_detection` on (`LocalConversation._check_stuck_or_nudge`).

  It reads the last events of the active branch (at most 20, or more for a
  wide action-error streak), after the last user message and after the
  point a stuck conversation was resumed, and finds:

  1. the same action and the same observation 4 times in a row;
  2. the same failing action more than 3 times (at exactly 3 it nudges the
     model once per streak instead, with an `environment` message);
  3. an agent monologue: 3 agent messages with nothing between them;
  4. two actions and observations alternating, 6 of each.

  Its memory (the error already nudged for, the resume point) lives with
  the loaded conversation, as the SDK keeps it on its `LocalConversation`.
  The thresholds are the SDK's defaults: the server never passes others.
  """

  alias ActorBox.Agent.ToolCalls
  alias ActorBox.Conversations.EventLog
  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model

  @window 20
  @action_observation 4
  @action_error 3
  @monologue 3
  @alternating 6

  @observations ~w(ObservationEvent AgentErrorEvent UserRejectObservation)

  @doc "A fresh memory: nothing nudged, never resumed."
  def new, do: %{nudged: nil, resumed_after: nil}

  @doc """
  `mark_resumed`: a fresh window from the current end of the branch, for a
  run that resumes a stuck conversation.
  """
  def mark_resumed(memory, conv_dir, state) do
    last = conv_dir |> branch(state) |> Enum.take(1)

    %{memory | resumed_after: last |> List.first() |> then(&(&1 && Object.get(&1, "id")))}
  end

  @doc """
  `_check_stuck_or_nudge` without its writes: `{:nudge, text, memory}`
  when an action-error streak first reaches the threshold, `:stuck` when
  a stuck pattern is found, else `:ok`. `has_summary?` says whether a
  tool declares its own `summary` parameter.
  """
  def check(memory, conv_dir, state, has_summary?) do
    walk = branch(conv_dir, state)
    events = window(walk, memory, @window)

    case nudge(memory, walk, events, has_summary?) do
      {:nudge, text, memory} ->
        {:nudge, text, memory}

      nil ->
        if stuck?(memory, walk, events, has_summary?), do: :stuck, else: :ok
    end
  end

  # The active branch, newest first, read as far as a caller goes.
  defp branch(conv_dir, state) do
    EventLog.walk_back(
      conv_dir,
      Model.get(state, "leaf_event_id"),
      Model.get(state, "head_is_empty") == true
    )
  end

  # _events_since_last_user_message: the last `limit` events, oldest
  # first, after the last user message and the resume point.
  defp window(walk, memory, limit) do
    events = walk |> Enum.take(limit) |> Enum.reverse()

    events =
      case last_index(events, &user_message?/1) do
        nil -> events
        i -> Enum.drop(events, i + 1)
      end

    case memory.resumed_after do
      nil ->
        events

      id ->
        case last_index(events, &(Object.get(&1, "id") == id)) do
          nil -> events
          i -> Enum.drop(events, i + 1)
        end
    end
  end

  defp last_index(events, fun) do
    events
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.find_value(fn {event, i} -> if fun.(event), do: i end)
  end

  defp user_message?(event),
    do: kind(event) == "MessageEvent" and Object.get(event, "source") == "user"

  defp kind(event), do: Object.get(event, "kind")
  defp action?(event), do: kind(event) == "ActionEvent"
  defp observation?(event), do: kind(event) in @observations

  ## is_stuck

  defp stuck?(memory, walk, events, has_summary?) do
    if length(events) < min(@action_observation, min(@action_error, @monologue)) do
      false
    else
      {actions, observations} = collect(events, @action_observation)

      repeating_action_observation?(actions, observations, has_summary?) or
        repeating_action_error?(memory, walk, events, has_summary?) or
        monologue?(events) or
        (length(events) >= @alternating and alternating?(events, has_summary?))
    end
  end

  # The last `max` actions and observations, most recent first.
  defp collect(events, max) do
    events
    |> Enum.reverse()
    |> Enum.reduce_while({[], []}, fn event, {actions, observations} ->
      {actions, observations} =
        cond do
          action?(event) and length(actions) < max -> {[event | actions], observations}
          observation?(event) and length(observations) < max -> {actions, [event | observations]}
          true -> {actions, observations}
        end

      if length(actions) >= max and length(observations) >= max,
        do: {:halt, {actions, observations}},
        else: {:cont, {actions, observations}}
    end)
    |> then(fn {actions, observations} -> {Enum.reverse(actions), Enum.reverse(observations)} end)
  end

  # Scenario 1.
  defp repeating_action_observation?(actions, observations, has_summary?) do
    cond do
      invalid_calls_share_response?(Enum.take(actions, @action_observation)) ->
        false

      length(actions) >= @action_observation and length(observations) >= @action_observation ->
        [first_action | _] = actions
        [first_observation | _] = observations

        Enum.all?(Enum.take(actions, @action_observation), &eq?(first_action, &1, has_summary?)) and
          Enum.all?(
            Enum.take(observations, @action_observation),
            &eq?(first_observation, &1, has_summary?)
          )

      true ->
        false
    end
  end

  # _action_error_pairs: a window wide enough for the widest response's
  # parallel calls.
  defp action_error_pairs(memory, walk, events, limit \\ @window) do
    events = events || window(walk, memory, limit)
    {actions, observations} = collect(events, length(events))

    widest =
      actions
      |> Enum.frequencies_by(&ToolCalls.batch_id/1)
      |> Map.values()
      |> Enum.max(fn -> 1 end)

    needed = @window + 2 * (widest - 1) * (@action_error + 1)

    if needed <= limit,
      do: {actions, observations},
      else: action_error_pairs(memory, walk, nil, needed)
  end

  # Scenario 2: one repeat past the threshold.
  defp repeating_action_error?(memory, walk, events, has_summary?) do
    {actions, observations} = action_error_pairs(memory, walk, events)
    streak(actions, observations, has_summary?) > @action_error
  end

  # _action_error_streak: trailing responses that repeat one failing action.
  defp streak([], _observations, _has), do: 0
  defp streak(_actions, [], _has), do: 0

  defp streak([reference | _] = actions, observations, has_summary?) do
    Enum.reduce_while(actions, {observations, nil, 0, nil}, fn action,
                                                               {remaining, reference_error,
                                                                streak, counted} ->
      case Enum.find_index(remaining, &answers?(&1, action)) do
        nil ->
          {:halt, {remaining, reference_error, streak, counted}}

        index ->
          {observation, remaining} = List.pop_at(remaining, index)

          if kind(observation) != "AgentErrorEvent" do
            {:halt, {remaining, reference_error, streak, counted}}
          else
            reference_error = reference_error || observation

            if same_error_action?(reference, action, reference_error, observation, has_summary?) do
              batch = ToolCalls.batch_id(action)

              if batch != counted,
                do: {:cont, {remaining, reference_error, streak + 1, batch}},
                else: {:cont, {remaining, reference_error, streak, counted}}
            else
              {:halt, {remaining, reference_error, streak, counted}}
            end
          end
      end
    end)
    |> elem(2)
  end

  # The observation answers the action: its call id, and its action id
  # when it names one.
  defp answers?(observation, action) do
    Object.get(observation, "tool_call_id") == Object.get(action, "tool_call_id") and
      (Object.get(observation, "action_id") == nil or
         Object.get(observation, "action_id") == Object.get(action, "id"))
  end

  defp same_error_action?(reference, action, reference_error, error, has_summary?) do
    cond do
      Object.get(reference, "tool_name") != Object.get(action, "tool_name") ->
        false

      Object.get(reference, "action") == nil and Object.get(action, "action") == nil and
        present?(Object.get(reference_error, "validation_errors")) and
          present?(Object.get(error, "validation_errors")) ->
        left = Object.get(reference_error, "validation_errors")
        right = Object.get(error, "validation_errors")

        if Enum.any?(
             left ++ right,
             &(Object.get(&1, "type") in ["value_error", "assertion_error"])
           ),
           do: eq?(reference, action, has_summary?),
           else:
             Enum.frequencies(Enum.map(left, &error_key/1)) ==
               Enum.frequencies(Enum.map(right, &error_key/1))

      true ->
        eq?(reference, action, has_summary?)
    end
  end

  defp present?(list), do: is_list(list) and list != []

  defp error_key(error) do
    loc = Enum.map(Object.get(error, "loc") || [], fn p -> if is_integer(p), do: 0, else: p end)
    {Object.get(error, "type"), loc}
  end

  # _invalid_calls_share_response: parallel invalid calls are not a loop
  # before the model has seen their errors.
  defp invalid_calls_share_response?(actions) do
    ids =
      for action <- actions,
          action?(action),
          Object.get(action, "action") == nil,
          do: ToolCalls.batch_id(action)

    length(ids) != length(Enum.uniq(ids))
  end

  # Scenario 3.
  defp monologue?(events) when length(events) < @monologue, do: false

  defp monologue?(events) do
    events
    |> Enum.reverse()
    |> Enum.reduce_while(0, fn event, count ->
      cond do
        kind(event) == "MessageEvent" and Object.get(event, "source") == "agent" ->
          {:cont, count + 1}

        kind(event) == "MessageEvent" and Object.get(event, "source") == "user" ->
          {:halt, count}

        kind(event) == "MessageEvent" ->
          {:cont, count}

        kind(event) == "CondensationSummaryEvent" ->
          {:cont, count}

        true ->
          {:halt, count}
      end
    end)
    |> Kernel.>=(@monologue)
  end

  # Scenario 4.
  defp alternating?(events, has_summary?) do
    {actions, observations} =
      events
      |> Enum.reverse()
      |> Enum.reduce_while({[], []}, fn event, {actions, observations} ->
        {actions, observations} =
          cond do
            action?(event) and length(actions) < @alternating ->
              {actions ++ [event], observations}

            kind(event) in ["ObservationEvent", "AgentErrorEvent"] and
                length(observations) < @alternating ->
              {actions, observations ++ [event]}

            true ->
              {actions, observations}
          end

        if length(actions) == @alternating and length(observations) == @alternating,
          do: {:halt, {actions, observations}},
          else: {:cont, {actions, observations}}
      end)

    cond do
      invalid_calls_share_response?(actions) ->
        false

      length(actions) == @alternating and length(observations) == @alternating ->
        pairs = fn list ->
          Enum.all?(0..(@alternating - 3), fn i ->
            eq?(Enum.at(list, i), Enum.at(list, i + 2), has_summary?)
          end)
        end

        pairs.(actions) and pairs.(observations)

      true ->
        false
    end
  end

  ## get_action_error_nudge

  defp nudge(memory, walk, events, has_summary?) do
    {actions, observations} = action_error_pairs(memory, walk, events)

    if streak(actions, observations, has_summary?) == @action_error do
      [action | _] = actions

      error =
        Enum.find(observations, fn o ->
          kind(o) == "AgentErrorEvent" and answers?(o, action)
        end)

      if Object.get(error, "id") == memory.nudged do
        nil
      else
        name = Object.get(action, "tool_name")
        text = Object.get(error, "error")

        message =
          if Object.get(action, "action") == nil and
               present?(Object.get(error, "validation_errors")),
             do:
               "Your calls to `#{name}` have failed validation #{@action_error} times " <>
                 "without resolving the failing fields. Latest error: #{text}. Correct the " <>
                 "invalid or missing fields or try a different approach before calling this tool again.",
             else:
               "You've called `#{name}` with the same arguments #{@action_error} times in a row " <>
                 "and gotten the same error each time: #{text}. Repeating the exact same call " <>
                 "again will not work — review the error message and either correct the " <>
                 "arguments or try a different approach."

        {:nudge, message, %{memory | nudged: Object.get(error, "id")}}
      end
    end
  end

  ## _event_eq

  # Fields compare as Python's == compares them: dicts by key, whatever
  # the order their keys were written in; lists in order; a bool as the
  # number it is (True == 1 == 1.0). Erlang's == already takes 1 == 1.0,
  # in maps and lists too.
  defp same?(a, b, field), do: norm(Object.get(a, field)) == norm(Object.get(b, field))

  defp norm(%Object{pairs: pairs}), do: Map.new(pairs, fn {k, v} -> {k, norm(v)} end)
  defp norm(list) when is_list(list), do: Enum.map(list, &norm/1)
  defp norm(true), do: 1
  defp norm(false), do: 0
  defp norm(value), do: value

  defp eq?(a, b, has_summary?) do
    cond do
      kind(a) != kind(b) ->
        false

      kind(a) == "ActionEvent" ->
        if Object.get(a, "action") == nil and Object.get(b, "action") == nil do
          Object.get(a, "source") == Object.get(b, "source") and
            Object.get(a, "tool_name") == Object.get(b, "tool_name") and
            norm(validated_arguments(a, has_summary?)) ==
              norm(validated_arguments(b, has_summary?))
        else
          Enum.all?(~w(source thought action tool_name), &same?(a, b, &1))
        end

      kind(a) == "ObservationEvent" ->
        Enum.all?(~w(source observation tool_name), &same?(a, b, &1))

      kind(a) == "AgentErrorEvent" ->
        same?(a, b, "source") and same?(a, b, "error")

      kind(a) == "MessageEvent" ->
        same?(a, b, "source") and same?(a, b, "llm_message")

      true ->
        norm(a) == norm(b)
    end
  end

  # _validated_arguments: the call's arguments without the SDK's own
  # security_risk and summary fields.
  defp validated_arguments(event, has_summary?) do
    raw = event |> Object.get("tool_call") |> then(&(&1 && Object.get(&1, "arguments")))

    case is_binary(raw) && PyJSON.decode(raw) do
      {:ok, %Object{} = arguments} ->
        arguments = Object.delete(arguments, "security_risk")

        if has_summary?.(Object.get(event, "tool_name")),
          do: arguments,
          else: Object.delete(arguments, "summary")

      {:ok, other} ->
        other

      _ ->
        raw
    end
  end
end
