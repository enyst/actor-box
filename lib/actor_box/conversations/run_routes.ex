defmodule ActorBox.Conversations.RunRoutes do
  @moduledoc """
  The routes that run the agent, as the Python server answers them:

  - `POST /api/conversations/{id}/events` (`send_message`): the
    conversation is woken first (404 `Conversation not found: <id>`), then
    the `SendMessageRequest` validated (422), then the message delivered
    and, with `run`, a run started (or asked of the one going). A
    `message_id` already saved is not saved again; with `run` the resend
    starts a run only while the conversation is idle and the message is
    still the latest event the agent reads. With `sender_conversation_id`
    the sender is checked (422) and its line opens the message
    (`ActorBox.Conversations.Sender`).
  - `POST /api/conversations/{id}/run`: 409 while a run is going.
  - `POST /api/conversations/{id}/pause` and `/interrupt`; a pause during
    a step's tool calls is parked for the step's end.

  Unknown conversations answer 404 `Not Found` on the last three. See
  `ActorBox.Conversations.Run`.
  """

  alias ActorBox.{PyJSON, Requests}
  alias ActorBox.PyJSON.Object

  alias ActorBox.Conversations.{
    API,
    AskUser,
    EventLog,
    Goal,
    Lifecycle,
    Loaded,
    Reactions,
    Run,
    Sender,
    Store
  }

  alias ActorBox.Settings.Model

  @awaits_confirmation "Message saved, but a step waits for confirmation. Send it again with the same message_id after the decision."

  @already_running "Conversation already running. Wait for completion or pause first."

  @doc "`POST /api/conversations/{conversation_id}/events`."
  def send_message(conversation_id, body, author \\ nil, approve_pending \\ true) do
    case API.uuid(conversation_id, ["path", "conversation_id"]) do
      {:error, path_errors} ->
        body_errors =
          case Requests.body("SendMessageRequest", body) do
            {:errors, errors} -> errors
            _ -> []
          end

        Requests.unprocessable(path_errors ++ body_errors)

      {:ok, hex} ->
        not_found =
          {:json, 404, PyJSON.object(detail: "Conversation not found: #{Store.dashed(hex)}")}

        case answer_unlocked(hex, body, author) do
          nil -> send_woken(hex, body, not_found, author, approve_pending)
          response -> response
        end
    end
  end

  # What a loaded conversation's message gets without waiting for the step
  # that holds it (its tool calls), as in Python, where nothing below takes
  # the state lock: a refused body (422), a saved message_id sent again
  # while a run goes (EventService.send_message returns at once), or a
  # message parked for the step's end. nil otherwise, for the locked path.
  defp answer_unlocked(hex, body, author) do
    {dir, _cipher, catalog} = API.catalog()
    conv_dir = Path.join(dir, hex)

    with %{} <- catalog.records[hex],
         false <- Store.archived?(dir, hex),
         %{} = entry <- Loaded.get(dir, hex) do
      case Requests.body("SendMessageRequest", body) do
        {:error, response} ->
          response

        {:errors, errors} ->
          Requests.unprocessable(errors)

        {:ok, request} ->
          id = Model.get(request, "message_id")

          cond do
            not Run.running?(conv_dir) ->
              nil

            true ->
              case sender(hex, entry, request) do
                {:error, response} ->
                  response

                {:ok, line, sender} ->
                  if id != nil and Run.saved?(conv_dir, id),
                    do: success(),
                    else: park(dir, hex, request, line, sender, author)
              end
          end
      end
    else
      _ -> nil
    end
  end

  # A message sent while a step's tool calls hold the state lock is
  # parked and saved when the step ends; the run going reads it (a run
  # asked for meets the one going). nil when no step holds it.
  defp park(dir, hex, request, line, sender, author) do
    conv_dir = Path.join(dir, hex)

    # A user's message ends a /goal loop going.
    Goal.stop(dir, hex)

    case Run.message(message_dump(request), line) do
      {:error, response} ->
        response

      {:ok, message} ->
        if Run.park_message(conv_dir, message, Model.get(request, "message_id"), author, sender) ==
             :parked,
           do: success()
    end
  end

  # The line and `sender` of a message another conversation sent (its
  # 422 when it cannot), as send_message checks it before saving.
  defp sender(hex, entry, request) do
    case Model.get(request, "sender_conversation_id") do
      nil ->
        {:ok, nil, nil}

      id ->
        case Sender.line(hex, Model.get(entry.stored, "tags"), id) do
          {:ok, line} -> {:ok, line, Sender.sender(id)}
          {:error, detail} -> {:error, {:json, 422, PyJSON.object(detail: detail)}}
        end
    end
  end

  defp message_dump(request),
    do: request |> Model.dump(:plaintext) |> PyJSON.Object.delete("sender_conversation_id")

  defp send_woken(hex, body, not_found, author, approve_pending) do
    Lifecycle.with_woken(
      hex,
      fn dir, cipher, entry ->
        case Requests.body("SendMessageRequest", body) do
          {:error, response} ->
            response

          {:errors, errors} ->
            Requests.unprocessable(errors)

          {:ok, request} ->
            case sender(hex, entry, request) do
              {:error, response} ->
                response

              {:ok, line, sender} ->
                deliver_woken(
                  dir,
                  hex,
                  cipher,
                  entry,
                  request,
                  line,
                  sender,
                  author,
                  approve_pending
                )
            end
        end
      end,
      not_found
    )
  end

  defp deliver_woken(dir, hex, cipher, entry, request, line, sender, author, approve_pending) do
    message_id = Model.get(request, "message_id")
    run = Model.get(request, "run")
    conv_dir = Path.join(dir, hex)
    resent = message_id != nil and Run.saved?(conv_dir, message_id)

    if resent do
      # Sent again (its content, whatever it is, not read): a
      # run starts only if none has read it.
      if run and not Run.running?(conv_dir) and
           Run.unread?(conv_dir, entry, message_id, approve_pending),
         do: run_or_refuse(dir, hex, entry, approve_pending),
         else: success()
    else
      # A user's message ends a /goal loop going (its status logged
      # first).
      entry = if Goal.stop(dir, hex), do: Loaded.get(dir, hex) || entry, else: entry

      with {:ok, message} <- Run.message(message_dump(request), line),
           {:ok, entry} <-
             Run.deliver(dir, hex, cipher, entry, message, message_id, author, sender) do
        if run, do: run_or_refuse(dir, hex, entry, approve_pending), else: success()
      else
        {:error, response} -> response
      end
    end
  end

  @doc """
  `POST /api/conversations/{conversation_id}/ask_user/answer`
  (`answer_ask_user`): an archived conversation is refused (410) and an
  unknown one a 404 before the body is read; then the `ask_user` feature
  (409 when off). `LocalConversation.answer_ask` saves an
  `AskUserAnswerEvent` for the pending question (400 when `ask_id` is not
  it, or the option does not exist), then the message the agent reads is
  sent and the agent runs (the message saved, then 429 when the server is
  full). The saved event is the answer.
  """
  def answer_ask(conversation_id, body, author \\ nil) do
    guarded(conversation_id, "AskUserAnswerRequest", body, fn hex, request ->
      with nil <-
             ActorBox.Settings.Experimental.require("ask_user", "Decision cards are turned off") do
        Lifecycle.with_woken(
          hex,
          fn dir, cipher, entry -> answer_woken(dir, hex, cipher, entry, request, author) end,
          conversation_not_found(hex)
        )
      end
    end)
  end

  @doc """
  `POST /api/conversations/{conversation_id}/reactions` (`react_to_message`):
  as `answer_ask/3` up to the body (`ReactionRequest`); then
  `LocalConversation.react` under the state lock (400 with its reason when
  there is no such message). The answer is the `ReactionEvent`: saved, or
  held back (no `parent_id`) while tool calls wait for their results. It
  does not run the agent.
  """
  def react(conversation_id, body) do
    guarded(conversation_id, "ReactionRequest", body, fn hex, request ->
      Lifecycle.with_woken(
        hex,
        fn dir, cipher, entry ->
          conv_dir = Path.join(dir, hex)

          Run.locked(conv_dir, fn ->
            entry = Loaded.get(dir, hex) || entry

            case Reactions.user_reaction(
                   conv_dir,
                   entry.state,
                   Model.get(request, "emoji"),
                   Model.get(request, "target_event_id"),
                   Model.get(request, "removed")
                 ) do
              {:error, message} ->
                {:json, 400, PyJSON.object(detail: message)}

              {:held, event} ->
                {:json, 200, Reactions.with_parent(event, nil)}

              {:save, event} ->
                {_entry, written} = Run.append_written(dir, hex, entry, event, cipher)
                {:json, 200, Reactions.with_parent(event, Object.get(written, "parent_id"))}
            end
          end)
        end,
        conversation_not_found(hex)
      )
    end)
  end

  # The event routers' dependencies: refuse_archived (410) and
  # get_event_service (404) before the body; both read the path, so a bad
  # id lists its error twice.
  defp guarded(conversation_id, model, body, fun) do
    with {:ok, hex} <- API.uuid(conversation_id, ["path", "conversation_id"]),
         {dir, _cipher, catalog} = API.catalog(),
         true <- Map.has_key?(catalog.records, hex) or conversation_not_found(hex),
         false <- Store.archived?(dir, hex) and Lifecycle.archived_response() do
      with_body(conversation_id, model, body, fun)
    else
      {:error, path_errors} ->
        body_errors =
          case Requests.body(model, body) do
            {:errors, errors} -> errors
            _ -> []
          end

        Requests.unprocessable(path_errors ++ path_errors ++ body_errors)

      response ->
        response
    end
  end

  defp answer_woken(dir, hex, cipher, entry, request, author) do
    conv_dir = Path.join(dir, hex)
    ask_id = Model.get(request, "ask_id")
    option = Model.get(request, "option_index")
    text = Model.get(request, "text")

    saved =
      Run.locked(conv_dir, fn ->
        entry = Loaded.get(dir, hex) || entry
        pending = AskUser.pending(conv_dir, entry.state)
        words = if is_binary(text), do: ActorBox.Settings.Validators.py_strip(text), else: ""
        words = if words == "", do: nil, else: words

        cond do
          pending == nil or pending.ask_id != ask_id ->
            {:invalid, "That question is not waiting for an answer."}

          option != nil and option >= length(pending.labels) ->
            {:invalid,
             "The question has #{length(pending.labels)} options; there is no option #{option}."}

          option == nil and words == nil ->
            {:invalid, AskUser.no_answer_error(ask_id)}

          true ->
            event =
              PyJSON.object(
                id: EventLog.uuid4(),
                timestamp: EventLog.timestamp(),
                source: "user",
                parent_id: nil,
                ask_id: ask_id,
                option_index: option,
                option_label: if(option != nil, do: Enum.at(pending.labels, option)),
                text: words,
                kind: "AskUserAnswerEvent"
              )

            # Saved without its None fields (the parent stamped), answered
            # with them.
            saved = %{event | pairs: Enum.reject(event.pairs, fn {_, v} -> v == nil end)}
            {entry, written} = Run.append_written(dir, hex, entry, saved, cipher)
            answer = Object.put(event, "parent_id", Object.get(written, "parent_id"))
            {:ok, entry, answer, AskUser.answer_text(pending, option, words)}
        end
      end)

    case saved do
      {:invalid, detail} ->
        {:json, 400, PyJSON.object(detail: detail)}

      {:ok, entry, answer, text} ->
        # send_message(run=True): a user's message ends a /goal loop going.
        entry = if Goal.stop(dir, hex), do: Loaded.get(dir, hex) || entry, else: entry
        message = PyJSON.object(role: "user", content: [PyJSON.object(type: "text", text: text)])

        with {:ok, message} <- Run.message(message, nil),
             {:ok, _entry} <- Run.deliver(dir, hex, cipher, entry, message, nil, author, nil) do
          case Run.request(dir, hex) do
            :ok ->
              {:json, 200, answer}

            :limit ->
              {:json, 429, PyJSON.object(detail: saved_over_limit(hex))}
          end
        else
          {:error, response} -> response
        end
    end
  end

  @doc "`POST /api/conversations/{conversation_id}/run`."
  def run(conversation_id) do
    with_id(conversation_id, fn hex ->
      Lifecycle.with_woken(hex, fn dir, _cipher, _entry ->
        case Run.start(dir, hex) do
          :ok -> success()
          :already_running -> {:json, 409, PyJSON.object(detail: @already_running)}
          :limit -> run_limit()
        end
      end)
    end)
  end

  @doc "`POST /api/conversations/{conversation_id}/pause`."
  def pause(conversation_id) do
    with_id(conversation_id, fn hex ->
      {dir, _cipher, _catalog} = API.catalog()

      # During a step's tool calls the pause is parked for the step's end
      # and answered at once, as Python's is.
      case Run.park_pause_or_lock(Path.join(dir, hex), fn ->
             Lifecycle.with_woken(hex, fn dir, cipher, _entry ->
               Run.pause(dir, hex, cipher)
               success()
             end)
           end) do
        :parked -> success()
        {:ok, response} -> response
      end
    end)
  end

  @doc "`POST /api/conversations/{conversation_id}/interrupt`."
  def interrupt(conversation_id) do
    with_id(conversation_id, fn hex ->
      Lifecycle.with_woken(hex, fn dir, cipher, _entry ->
        Run.interrupt(dir, hex, cipher)
        success()
      end)
    end)
  end

  @doc """
  `POST /api/conversations/{conversation_id}/events/respond_to_confirmation`
  (`EventService.respond_to_confirmation`): accepting runs the
  conversation (a run going already is a success), so the waiting actions
  run first; rejecting gives each a `UserRejectObservation`.
  """
  def respond_to_confirmation(conversation_id, body) do
    # get_event_service is a dependency: with a valid id it resolves first
    # (its 404 names the conversation), before the body is validated.
    case API.uuid(conversation_id, ["path", "conversation_id"]) do
      {:ok, hex} ->
        {_dir, _cipher, catalog} = API.catalog()

        if Map.has_key?(catalog.records, hex),
          do: respond_known(conversation_id, body),
          else: conversation_not_found(hex)

      {:error, _} ->
        respond_known(conversation_id, body)
    end
  end

  defp respond_known(conversation_id, body) do
    with_body(conversation_id, "ConfirmationResponseRequest", body, fn hex, request ->
      Lifecycle.with_woken(
        hex,
        fn dir, cipher, _entry ->
          # Accepting runs (a run going already is a success).
          if Model.get(request, "accept") do
            if Run.start(dir, hex) == :limit, do: run_limit(), else: success()
          else
            Run.reject(dir, hex, cipher, Model.get(request, "reason"))
            success()
          end
        end,
        conversation_not_found(hex)
      )
    end)
  end

  @doc "`POST /api/conversations/{conversation_id}/confirmation_policy`."
  def set_confirmation_policy(conversation_id, body) do
    with_body(conversation_id, "SetConfirmationPolicyRequest", body, fn hex, request ->
      # conversation_service.get_event_service, then a bare NotFound.
      Lifecycle.with_woken(
        hex,
        fn dir, cipher, _entry ->
          Run.set_confirmation_policy(dir, hex, cipher, Model.get(request, "policy"))
          success()
        end,
        {:json, 404, PyJSON.object(detail: "Not Found")}
      )
    end)
  end

  @doc "`POST /api/conversations/{conversation_id}/security_analyzer`."
  def set_security_analyzer(conversation_id, body) do
    with_body(conversation_id, "SetSecurityAnalyzerRequest", body, fn hex, request ->
      Lifecycle.with_woken(
        hex,
        fn dir, cipher, _entry ->
          Run.set_security_analyzer(dir, hex, cipher, Model.get(request, "security_analyzer"))
          success()
        end,
        {:json, 404, PyJSON.object(detail: "Not Found")}
      )
    end)
  end

  defp conversation_not_found(hex),
    do: {:json, 404, PyJSON.object(detail: "Conversation not found: #{Store.dashed(hex)}")}

  # FastAPI's request validation: the path's and the body's errors together.
  defp with_body(conversation_id, model, body, fun) do
    path = API.uuid(conversation_id, ["path", "conversation_id"])
    request = Requests.body(model, body)

    case {path, request} do
      {_, {:error, response}} ->
        response

      {{:ok, hex}, {:ok, request}} ->
        fun.(hex, request)

      _ ->
        path_errors = with {:error, errors} <- path, do: errors
        body_errors = with {:errors, errors} <- request, do: errors
        path_errors = if is_list(path_errors), do: path_errors, else: []
        body_errors = if is_list(body_errors), do: body_errors, else: []
        Requests.unprocessable(path_errors ++ body_errors)
    end
  end

  # EventService.run(approve_pending=False): a step waiting for
  # confirmation is not approved by this message (ConversationAwaitsConfirmation).
  defp run_or_refuse(dir, hex, entry, approve_pending) do
    if not approve_pending and not Run.running?(Path.join(dir, hex)) and
         Model.get(entry.state, "execution_status") == "waiting_for_confirmation" do
      {:json, 409, PyJSON.object(detail: @awaits_confirmation)}
    else
      case Run.request(dir, hex) do
        :ok -> success()
        :limit -> {:json, 429, PyJSON.object(detail: saved_over_limit(hex))}
      end
    end
  end

  @doc "EventService.send_message's 429: the message is saved, the run is not."
  def saved_over_limit(hex),
    do:
      "Message saved, but the conversation run limit was reached. Retry POST /api/conversations/#{Store.dashed(hex)}/run without resending the message."

  defp run_limit, do: {:json, 429, PyJSON.object(detail: Run.run_limit())}

  defp with_id(conversation_id, fun) do
    case API.uuid(conversation_id, ["path", "conversation_id"]) do
      {:ok, hex} -> fun.(hex)
      {:error, errors} -> Requests.unprocessable(errors)
    end
  end

  defp success, do: {:json, 200, PyJSON.object(success: true)}
end
