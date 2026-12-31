defmodule ActorBox.Projects.Wake do
  @moduledoc """
  What a project's coordinator hears from its members (`project_wake.py`).

  - `notify_finished/5` (`notify_coordinator`): a member's turn ended. A
    turn the coordinator started wakes it with the member's final message
    (`update_line`); a turn the user started is saved without a run, for
    its awareness (`user_turn_line`); a turn another conversation started
    is not passed on, so an update the coordinator answered never starts
    another round.
  - `notify_stopped/5` (`notify_coordinator_of_stop`): a member the
    coordinator started stopped on the user. Confirmation, an error or
    stuck wake it (`stop_line`); a pause is saved without a run
    (`paused_line`).
  - `relay_user_message/3`: a copy of the user's message to a member, saved
    without a run (`user_message_line`).

  Each message records the member as its `sender`. A coordinator that waits
  for confirmation keeps the update for its next run, since a run would
  approve its pending action; a full server runs it once a slot frees. A
  failed save is tried three times. Nothing is sent when the project or
  its coordinator is gone, when the coordinator is the member itself, or
  when the coordinator left the project.

  Not ported: answers to the coordinator's cards passed on to a member
  (`pass_on_answer`, `card_line`; `ask_user` is not ported), reactions,
  and the catch-up after a restart (`reconcile_coordinator_updates`).
  """

  require Logger

  alias ActorBox.Conversations.{API, Lifecycle, Loaded, Run, Sender}
  alias ActorBox.Projects
  alias ActorBox.Projects.Prompts
  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model

  @attempts 3
  @retry_ms [1_000, 5_000]
  @free_slot_poll_ms 500

  @doc "`notify_coordinator`. Returns whether a message was saved."
  def notify_finished(member, project, turn, text, turn_sender) do
    by_user = turn_sender == nil

    with true <- by_user or from_conversation?(turn_sender),
         {:ok, coordinator} <- coordinator(member, project),
         true <- by_user or turn_sender == Sender.sender(coordinator) do
      title = title(member)
      asked = turn == "asking"

      line =
        if by_user,
          do: Prompts.user_turn_line(title, member, asked),
          else: Prompts.update_line(title, member, asked)

      deliver(coordinator, project, member, [line, Prompts.update_text(text)], not by_user)
    else
      _ -> false
    end
  end

  @doc "`notify_coordinator_of_stop`. Returns whether a message was saved."
  def notify_stopped(member, project, status, text, turn_sender) do
    with true <- turn_sender != nil,
         {:ok, coordinator} <- coordinator(member, project),
         true <- turn_sender == Sender.sender(coordinator) do
      title = title(member)
      paused = status == "paused"

      line =
        if paused,
          do: Prompts.paused_line(title, member),
          else: Prompts.stop_line(title, member, status)

      deliver(coordinator, project, member, [line, Prompts.update_text(text)], not paused)
    else
      _ -> false
    end
  end

  @doc "`relay_user_message`. Returns whether a copy was saved."
  def relay_user_message(member, project, text) do
    with true <- String.trim(text) != "",
         {:ok, coordinator} <- coordinator(member, project) do
      deliver(
        coordinator,
        project,
        member,
        [Prompts.user_message_line(title(member), member), Prompts.update_text(text)],
        false
      )
    else
      _ -> false
    end
  end

  # _coordinator: the project's coordinator, other than the member.
  defp coordinator(member, project) do
    with %Object{} = record <- Enum.find(Projects.all(), &(Object.get(&1, "id") == project)),
         coordinator when is_binary(coordinator) <-
           Object.get(record, "coordinator_conversation_id"),
         false <- coordinator == member do
      {:ok, coordinator}
    else
      _ -> :none
    end
  end

  defp from_conversation?(sender),
    do: is_binary(sender) and String.starts_with?(sender, "conversation:")

  defp title(hex) do
    {dir, cipher, catalog} = API.catalog()

    case API.get_info(dir, cipher, catalog, hex) do
      nil -> nil
      info -> Model.get(info, "title")
    end
  end

  # _deliver: saved in the coordinator, as from the member, and with `run`
  # run, unless it waits for confirmation. True once saved.
  defp deliver(coordinator, project, member, texts, run) do
    message =
      PyJSON.object(
        role: "user",
        content: Enum.map(texts, &PyJSON.object(type: "text", text: &1))
      )

    {:ok, message} = Run.message(message)
    attempt(coordinator, project, member, message, run, 1)
  end

  defp attempt(coordinator, project, member, message, run, n) do
    {dir, _cipher, _catalog} = API.catalog()
    conv_dir = Path.join(dir, coordinator)

    # While a step's tool calls hold the state lock, the message is parked
    # for the step's end and the run going reads it (send_message's
    # _park_or_lock_state).
    result =
      if parks?(dir, coordinator, project) and
           Run.park_message(conv_dir, message, nil, nil, Sender.sender(member)) == :parked,
         do: {:saved, :ok},
         else: locked_attempt(coordinator, project, member, message, run)

    retry(result, coordinator, project, member, message, run, n)
  end

  defp parks?(dir, coordinator, project) do
    case Loaded.get(dir, coordinator) do
      nil ->
        false

      entry ->
        tags = tags_object(Model.get(entry.stored, "tags") || %Object{})
        Object.get(tags, "project") == project and Run.running?(Path.join(dir, coordinator))
    end
  end

  defp locked_attempt(coordinator, project, member, message, run) do
    Lifecycle.with_woken(
      coordinator,
      fn dir, cipher, entry ->
        tags = Model.get(entry.stored, "tags") || %Object{}

        if Object.get(tags_object(tags), "project") != project do
          :left
        else
          run = run and Model.get(entry.state, "execution_status") != "waiting_for_confirmation"

          case Run.deliver(
                 dir,
                 coordinator,
                 cipher,
                 entry,
                 message,
                 nil,
                 nil,
                 Sender.sender(member)
               ) do
            {:ok, _entry} -> {:saved, run && Run.request(dir, coordinator)}
            {:error, _} -> :failed
          end
        end
      end,
      :gone
    )
  end

  defp retry(result, coordinator, project, member, message, run, n) do
    case result do
      {:saved, :limit} ->
        run_when_free(coordinator)
        true

      {:saved, _} ->
        true

      outcome when outcome in [:left, :gone] ->
        false

      _ when n < @attempts ->
        delay = Enum.at(@retry_ms, min(n - 1, length(@retry_ms) - 1))

        Logger.info(
          "Delivering to coordinator #{coordinator} failed; retrying in #{div(delay, 1000)}s"
        )

        Process.sleep(delay)
        attempt(coordinator, project, member, message, run, n + 1)

      other ->
        Logger.warning("Delivering to coordinator #{coordinator} failed: #{inspect(other)}")
        false
    end
  end

  defp tags_object(%Model{} = tags), do: Model.dump(tags, :plaintext)
  defp tags_object(tags), do: tags

  # run_saved_message_when_free: the update is saved; its run waits for a
  # slot, for as long as the coordinator is loaded.
  defp run_when_free(coordinator) do
    Logger.info("Coordinator #{coordinator} got an update; waiting for a run slot")

    Task.start(fn -> wait_for_slot(coordinator) end)
  end

  defp wait_for_slot(coordinator) do
    Process.sleep(@free_slot_poll_ms)
    {dir, _cipher, _catalog} = API.catalog()

    if Loaded.get(dir, coordinator) != nil and Run.request(dir, coordinator) == :limit,
      do: wait_for_slot(coordinator)
  end
end
