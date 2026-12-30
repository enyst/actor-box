defmodule ActorBox.Conversations.GoalRoutes do
  @moduledoc """
  `POST /api/conversations/{id}/goal`, `/goal/stop` and `/goal/resume`, as
  the Python server answers them (see `ActorBox.Conversations.Goal`):
  an unknown conversation is a bare 404, an empty objective or nothing to
  resume a 400 with the reason, a loop or run going a 409, a full server
  a 429.
  """

  alias ActorBox.{PyJSON, Requests}
  alias ActorBox.Conversations.{API, Goal, Lifecycle, Run}
  alias ActorBox.Settings.Model

  @not_found {:json, 404, PyJSON.object(detail: "Not Found")}
  @busy "Conversation run or goal loop already running."

  @doc "`start_goal_in_conversation`."
  def start(conversation_id, body) do
    path = API.uuid(conversation_id, ["path", "conversation_id"])

    case {path, Requests.body("StartGoalRequest", body)} do
      {_, {:error, response}} ->
        response

      {{:ok, hex}, {:ok, request}} ->
        woken(hex, fn dir ->
          Goal.start(
            dir,
            hex,
            Model.get(request, "objective"),
            Model.get(request, "max_iterations")
          )
        end)

      {path, request} ->
        path_errors = with {:error, errors} <- path, do: errors
        body_errors = with {:errors, errors} <- request, do: errors
        path_errors = if is_list(path_errors), do: path_errors, else: []
        body_errors = if is_list(body_errors), do: body_errors, else: []
        Requests.unprocessable(path_errors ++ body_errors)
    end
  end

  @doc "`stop_goal_in_conversation`: a success whether or not a loop was going."
  def stop(conversation_id) do
    with_id(conversation_id, fn hex ->
      woken(hex, fn dir ->
        Goal.stop(dir, hex)
        :ok
      end)
    end)
  end

  @doc "`resume_goal_in_conversation`."
  def resume(conversation_id) do
    with_id(conversation_id, fn hex -> woken(hex, &Goal.resume(&1, hex)) end)
  end

  # The loop is started (or stopped) after the conversation is woken, and
  # outside its lock, which the loop takes for its own writes.
  defp woken(hex, fun) do
    case Lifecycle.with_woken(hex, fn dir, _cipher, _entry -> {:woken, dir} end, @not_found) do
      {:woken, dir} -> answer(fun.(dir))
      response -> response
    end
  end

  defp answer(:ok), do: {:json, 200, PyJSON.object(success: true)}
  defp answer({:invalid, detail}), do: {:json, 400, PyJSON.object(detail: detail)}
  defp answer(:busy), do: {:json, 409, PyJSON.object(detail: @busy)}
  defp answer(:limit), do: {:json, 429, PyJSON.object(detail: Run.run_limit())}

  defp with_id(conversation_id, fun) do
    case API.uuid(conversation_id, ["path", "conversation_id"]) do
      {:ok, hex} -> fun.(hex)
      {:error, errors} -> Requests.unprocessable(errors)
    end
  end
end
