defmodule ActorBox.Conversations.Goal do
  @moduledoc """
  The `/goal` loop inside a conversation, as the Python server's
  `EventService.start_goal_loop` drives the SDK's `GoalController`.

  The objective is sent as a user message (sender `goal`), the agent runs,
  and after each run the agent's own LLM judges the whole transcript
  (`judge_goal`: no tools, never streamed, no call context; metered in the
  conversation's stats). An incomplete verdict sends a followup naming
  what is missing; a complete one, or the round cap, ends the loop. Each
  lifecycle point is logged as a `ConversationStateUpdateEvent` with key
  `goal` (a `GoalStatus`), for Canvas's status chip.

  One loop per conversation. It holds a run slot for its whole life (a
  full server refuses `/goal` with 429 before anything happens), and each
  round's run shares it. A paused or failed run, a judge that fails, the
  stop route, or an ordinary user message ends it as `interrupted`, which
  `/goal/resume` continues from the iteration it reached. Closing,
  archiving or deleting the conversation ends it without a status; a
  status left `active` is marked `interrupted` when the conversation is
  next woken.

  A run that ends on a question for the user (`ask_user`, `GoalAsked`)
  stops the loop as `interrupted`, before the judge: the user answers,
  then resumes it.
  """

  use GenServer

  require Logger

  alias ActorBox.Conversations.{AskUser, EventLog, Loaded, Run, RunSlots}
  alias ActorBox.LLM.{Call, Client}
  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model

  @table __MODULE__
  @supervisor ActorBox.Conversations.RunSupervisor
  @sender "goal"

  @judge_system """
  You are auditing whether a long-running GOAL has been COMPLETED by an AI \
  software agent.

  Derive the concrete requirements implied by the objective. For EACH requirement,
  look for authoritative evidence in the transcript: file contents, command
  output, or test results produced by the agent. Treat missing, uncertain, or
  merely-claimed-but-unverified evidence as NOT satisfied.

  Respond with STRICT JSONand nothing else, in exactly this shape:
  {"score": <float 0.0-1.0, probability the FULL objective is provably done>, \
  "complete": <true|false>, "missing": "<concise description of what remains, or \
  an empty string if complete>"}\
  """

  @followup """
  The goal is NOT yet complete (audit iteration \
  {iteration}).
  Outstanding: {missing}

  Inspect the real current state of the workspace (do not rely on memory). For \
  each remaining requirement, make concrete progress and gather authoritative \
  evidence by running the relevant tests/commands. Keep the full objective intact \
  and finish only once every requirement is provably satisfied.\
  """

  @resume "Resuming a goal that was paused or interrupted. " <>
            "Re-check the real current state of the workspace (do not rely on memory) and " <>
            "continue making concrete, verified progress toward the original objective. " <>
            "Finish only once every requirement is provably satisfied."

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set])
    {:ok, nil}
  end

  @doc "The sender the loop's own messages carry."
  def sender, do: @sender

  @doc "Whether a loop of `conv_dir` is going."
  def active?(conv_dir), do: loop(conv_dir) != nil

  defp loop(conv_dir) do
    case :ets.lookup(@table, Path.expand(conv_dir)) do
      [{_, pid, controller}] -> if Process.alive?(pid), do: {pid, controller}
      _ -> nil
    end
  end

  ## Starting

  @doc """
  `start_goal_loop` on a woken conversation: `:ok`, `{:invalid, detail}`,
  `:busy` (a loop or a run is going) or `:limit` (no run slot).
  """
  def start(dir, hex, objective, max_iterations) do
    if String.trim(objective) == "" do
      {:invalid, "Goal objective must not be empty."}
    else
      controller = %{objective: objective, max_iterations: max_iterations, iteration: 0}
      schedule(dir, hex, controller, false)
    end
  end

  @doc """
  `resume_goal_loop`: the last goal status's loop again, from the round it
  reached (at most one short of its cap), with the resume prompt.
  """
  def resume(dir, hex) do
    resume_last(dir, hex)
  catch
    # A saved count int() refuses (ValueError): a 400 with its words.
    {:invalid, _} = invalid -> invalid
  end

  defp resume_last(dir, hex) do
    case last_status(Path.join(dir, hex)) do
      %Object{} = last ->
        if Object.get(last, "status") in ["complete", "capped"] do
          {:invalid, "no_resumable_goal"}
        else
          with {:ok, controller} <- resumed(last),
               do: schedule(dir, hex, controller, true)
        end

      _ ->
        {:invalid, "no_resumable_goal"}
    end
  end

  @doc """
  The loop `resume_goal_loop` rebuilds from the last status: the saved
  counts read with `int()`, the round kept at least one short of the cap.
  `{:ok, controller}` or `{:invalid, reason}` (Python's ValueError).
  """
  def resumed(%Object{} = last) do
    cap = py_int(Object.get(last, "max_iterations"))

    if cap < 1 do
      {:invalid, "max_iterations must be >= 1."}
    else
      {:ok,
       %{
         objective: Object.get(last, "objective"),
         max_iterations: cap,
         iteration: min(py_int(Object.get(last, "iteration")), cap - 1)
       }}
    end
  catch
    {:invalid, _} = invalid -> invalid
  end

  # Python's int() of a saved JSON count: an integer, a float cut toward
  # zero, or a string of an integer.
  defp py_int(value) when is_integer(value), do: value
  defp py_int(value) when is_float(value), do: trunc(value)
  defp py_int(true), do: 1
  defp py_int(false), do: 0

  defp py_int(value) when is_binary(value) do
    case value |> String.trim() |> String.replace("_", "") |> Integer.parse() do
      {n, ""} ->
        n

      _ ->
        throw(
          {:invalid,
           "invalid literal for int() with base 10: #{ActorBox.Settings.Validators.py_repr(value)}"}
        )
    end
  end

  defp schedule(dir, hex, controller, resume) do
    conv_dir = Path.join(dir, hex)

    Run.locked(conv_dir, fn ->
      entry = Loaded.get(dir, hex)

      cond do
        active?(conv_dir) ->
          :busy

        Run.running?(conv_dir) or
            (entry != nil and Model.get(entry.state, "execution_status") == "running") ->
          :busy

        true ->
          spawn_loop(dir, hex, controller, resume)
      end
    end)
  end

  defp spawn_loop(dir, hex, controller, resume) do
    conv_dir = Path.join(dir, hex)

    {:ok, pid} =
      Task.Supervisor.start_child(
        @supervisor,
        fn ->
          receive do
            :go -> drive(dir, hex, resume)
            :stop -> :ok
          end
        end,
        restart: :temporary
      )

    # The slot is the loop's for its whole life; each round's run shares it.
    case RunSlots.acquire(pid) do
      {:ok, _slot} ->
        :ets.insert(@table, {Path.expand(conv_dir), pid, controller})
        send(pid, :go)
        :ok

      :full ->
        send(pid, :stop)
        :limit
    end
  end

  ## Stopping

  @doc """
  `stop_goal_loop`: end the loop of `conv_dir`, if one is going, logging an
  `interrupted` status. The run it started goes on.
  """
  def stop(dir, hex) do
    conv_dir = Path.join(dir, hex)

    case kill(conv_dir) do
      nil -> false
      controller -> emit(dir, hex, controller, false, "interrupted", nil)
    end
  end

  @doc """
  End the loop of `conv_dir` without a trace (its conversation closes):
  called holding the state lock, or as the server stops.
  """
  def drop(conv_dir) do
    kill_now(conv_dir)

    # A judge call still out belongs to the closed conversation: its answer
    # is not metered into the next one.
    # Every one still out (a stopped loop's, then a resumed one's).
    # A judge whose own answer met the close (its access found the
    # conversation idle) is not killed in the middle of the close's
    # bookkeeping: it is unlisted, and drops its answer (`meter_judge/5`).
    for {{:judge, _, pid} = key} <-
          :ets.match_object(@table, {{:judge, Path.expand(conv_dir), :_}}) do
      if pid != self(), do: Process.exit(pid, :kill)
      :ets.delete(@table, key)
    end

    :ok
  end

  # Under the state lock, so the loop is never cut off in the middle of a
  # write (Python's cancelled loop also waits for the lock, to log its
  # status).
  # With no loop going nothing waits (a message during a step's tool calls
  # is answered at once).
  defp kill(conv_dir) do
    if loop(conv_dir) == nil,
      do: nil,
      else: Run.locked(conv_dir, fn -> kill_now(conv_dir) end)
  end

  defp kill_now(conv_dir) do
    case loop(conv_dir) do
      nil ->
        :ets.delete(@table, Path.expand(conv_dir))
        nil

      {pid, _} ->
        ref = Process.monitor(pid)
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^ref, _, _, _} -> :ok
        end

        # The controller as the loop last saved it.
        [{_, _, controller}] = :ets.take(@table, Path.expand(conv_dir))
        controller
    end
  end

  ## The loop (_run_goal_loop)

  defp drive(dir, hex, resume) do
    conv_dir = Path.join(dir, hex)
    controller = controller(conv_dir)

    try do
      emit(dir, hex, controller, true, "running", nil)
      send_user(dir, hex, if(resume, do: @resume, else: controller.objective))
      rounds(dir, hex, conv_dir)
    rescue
      error ->
        Logger.error("Goal loop failed: #{Exception.message(error)}")
        emit(dir, hex, controller(conv_dir), false, "interrupted", nil)
    catch
      kind, reason ->
        Logger.error("Goal loop failed: #{inspect({kind, reason})}")
        emit(dir, hex, controller(conv_dir), false, "interrupted", nil)
    after
      :ets.delete(@table, Path.expand(conv_dir))
    end
  end

  defp controller(conv_dir) do
    [{_, _, controller}] = :ets.lookup(@table, Path.expand(conv_dir))
    controller
  end

  defp save_controller(conv_dir, controller),
    do: :ets.update_element(@table, Path.expand(conv_dir), {3, controller})

  defp rounds(dir, hex, conv_dir) do
    Run.start(dir, hex)
    await_run(conv_dir)

    case status(dir, hex) do
      status when status in ["paused", "error"] ->
        Logger.info("Goal loop halted early: status=#{status}")
        emit(dir, hex, controller(conv_dir), false, "interrupted", nil)

      _ ->
        if asked?(dir, hex),
          do: asked(dir, hex, conv_dir),
          else: judged_round(dir, hex, conv_dir)
    end
  end

  # GoalAsked: a run that ended on a question for the user (ask_user)
  # stops the loop, resumable, before any judging; a followup would land
  # over the question.
  defp asked?(dir, hex) do
    case Loaded.get(dir, hex) do
      %{state: state} -> AskUser.pending(Path.join(dir, hex), state) != nil
      _ -> false
    end
  end

  defp asked(dir, hex, conv_dir) do
    Logger.info("Goal loop stopped on a question for the user")
    emit(dir, hex, controller(conv_dir), false, "interrupted", nil)
  end

  defp judged_round(dir, hex, conv_dir) do
    # A stuck run goes on to the judge, as Python's does.
    controller = controller(conv_dir)
    verdict = judge(dir, hex, controller.objective)
    controller = %{controller | iteration: controller.iteration + 1}
    save_controller(conv_dir, controller)

    cond do
      Object.get(verdict, "complete") ->
        emit(dir, hex, controller, false, "complete", verdict)

      controller.iteration >= controller.max_iterations ->
        emit(dir, hex, controller, false, "capped", verdict)

      true ->
        emit(dir, hex, controller, true, "running", verdict)

        missing =
          case Object.get(verdict, "missing") do
            "" -> "Some requirements are not yet verified."
            missing -> missing
          end

        send_user(
          dir,
          hex,
          @followup
          |> String.replace("{iteration}", Integer.to_string(controller.iteration))
          |> String.replace("{missing}", missing)
        )

        rounds(dir, hex, conv_dir)
    end
  end

  # Until no run of the conversation goes (a chained run included).
  defp await_run(conv_dir) do
    case Run.runner_pid(conv_dir) do
      nil ->
        :ok

      pid ->
        ref = Process.monitor(pid)

        receive do
          {:DOWN, ^ref, _, _, _} -> await_run(conv_dir)
        end
    end
  end

  # Under the state lock: an interrupt that stopped the run has set its
  # status by then.
  defp status(dir, hex) do
    Run.locked(Path.join(dir, hex), fn ->
      case Loaded.get(dir, hex) do
        nil -> nil
        entry -> Model.get(entry.state, "execution_status")
      end
    end)
  end

  defp send_user(dir, hex, text) do
    message = PyJSON.object(role: "user", content: [PyJSON.object(type: "text", text: text)])
    {:ok, message} = Run.message(message)

    case Run.locked(Path.join(dir, hex), fn ->
           ActorBox.Conversations.Lifecycle.with_woken(
             hex,
             fn dir, cipher, entry ->
               Run.deliver(dir, hex, cipher, entry, message, nil, nil, @sender)
             end,
             :gone
           )
         end) do
      {:ok, _entry} -> :ok
      other -> raise "the goal's message was not delivered: #{inspect(other)}"
    end
  end

  # GoalStatus as a state update (never in the LLM's or the judge's context).
  defp emit(dir, hex, controller, active, status, verdict) do
    value =
      PyJSON.object(
        active: active,
        status: status,
        iteration: controller.iteration,
        max_iterations: controller.max_iterations,
        objective: controller.objective,
        verdict: verdict
      )

    Run.locked(Path.join(dir, hex), fn ->
      Run.log_event(dir, hex, EventLog.state_update("goal", value))
    end)

    true
  end

  ## The judge (judge_goal)

  defp judge(dir, hex, objective) do
    entry = Loaded.get(dir, hex) || raise "the conversation closed"
    llm = entry.state |> Model.get("agent") |> Model.dump(:plaintext) |> Object.get("llm")
    # A model router judges with the route it selects (RouterLLM.completion).
    llm =
      if ActorBox.LLM.Router.router?(llm),
        do: elem(ActorBox.LLM.Router.select(llm), 1),
        else: llm

    events = EventLog.read(Path.join(dir, hex))

    call = %Call{
      llm: Object.put(llm, "stream", false),
      messages: [
        %{role: "system", content: [part(@judge_system)]},
        %{role: "user", content: [part(judge_prompt(objective, transcript(events)))]}
      ],
      tools: [],
      sync: true
    }

    on_answer = fn response, info -> meter_judge(dir, hex, call, response, info) end

    # Its own process, not linked: a loop stopped while the judge works
    # leaves the call to finish and be metered, as Python's judge thread is.
    conv_key = Path.expand(Path.join(dir, hex))
    parent = self()

    # The loop lists the judge before letting it start, so a close (which
    # kills the loop, then every listed judge) either finds it or has killed
    # the loop first, and then the judge never calls.
    task =
      Task.Supervisor.async_nolink(@supervisor, fn ->
        loop = Process.monitor(parent)

        receive do
          {:judge_go, ^parent} ->
            Process.demonitor(loop, [:flush])

          {:DOWN, ^loop, _, _, _} ->
            :ets.delete(@table, {:judge, conv_key, self()})
            exit(:normal)
        end

        try do
          Client.generate(call, on_answer: on_answer)
        after
          :ets.delete(@table, {:judge, conv_key, self()})
        end
      end)

    :ets.insert(@table, {{:judge, conv_key, task.pid}})
    send(task.pid, {:judge_go, parent})

    case Task.await(task, :infinity) do
      {:ok, response, _info, _metered} -> parse_verdict(to_string(response.content || ""))
      {:error, error} -> raise "the judge failed: #{Exception.message(error)}"
    end
  end

  @doc """
  A judge's answer, metered while its conversation is still loaded, checked
  under its state lock. Every close drops the conversation's judges, so one
  that finds it closed (its own access closing it, idle) drops the answer
  rather than reopen it.
  """
  def meter_judge(dir, hex, call, response, info),
    do: Run.record_loaded_answer(dir, hex, call, response, info)

  defp part(text), do: %{type: "text", text: text, cache_prompt: false}

  @doc false
  def judge_prompt(objective, transcript),
    do: "<objective>\n#{objective}\n</objective>\n\n<transcript>\n#{transcript}\n</transcript>"

  @doc """
  `_render_transcript`: the events' LLM messages but the system prompt, as
  `role: text`, each message's text parts (an image part as `[Image: N
  URLs]`) joined by lines and stripped, empty ones left out.
  """
  def transcript(events) do
    events
    |> Run.llm_messages()
    |> Enum.reject(&(&1.role == "system"))
    |> Enum.flat_map(fn message ->
      text = message.content |> Enum.map(&content_text/1) |> Enum.join("\n") |> py_strip()
      if text == "", do: [], else: ["#{message.role}: #{text}"]
    end)
    |> Enum.join("\n\n")
  end

  defp content_text(part) do
    get = fn key ->
      case part do
        %Object{} -> Object.get(part, key)
        %{} -> Map.get(part, String.to_atom(key), Map.get(part, key))
      end
    end

    case get.("type") do
      "text" -> get.("text") || ""
      "image" -> "[Image: #{length(get.("image_urls") || [])} URLs]"
      _ -> ""
    end
  end

  @doc """
  `_parse_verdict`: the whole answer, else its first `{` to last `}`, as a
  JSON object; a score clamped to 0..1 (0 when not a number), `complete`
  as given (else score >= 1), `missing` as text. Unparseable: score 0, not
  complete.
  """
  def parse_verdict(raw) do
    raw = py_strip(raw)

    block =
      case Regex.run(~r/\{.*\}/su, raw) do
        [match] -> [match]
        _ -> []
      end

    data =
      Enum.find_value([raw | block], fn candidate ->
        case PyJSON.decode(candidate) do
          {:ok, %Object{} = data} -> data
          _ -> nil
        end
      end)

    if data == nil do
      Logger.warning("judge_goal: could not parse verdict: #{inspect(raw)}")
      verdict(0.0, false, "Judge verdict could not be parsed.")
    else
      score = data |> Object.get("score", 0.0) |> to_score() |> max(0.0) |> min(1.0)

      complete =
        if Object.has_key?(data, "complete"),
          do: truthy?(Object.get(data, "complete")),
          else: score >= 1.0

      verdict(score, complete, missing_text(Object.get(data, "missing")))
    end
  end

  defp verdict(score, complete, missing),
    do: PyJSON.object(score: score, complete: complete, missing: missing)

  # float(x): numbers, numeric strings, booleans; else 0.
  defp to_score(value) when is_float(value), do: value
  defp to_score(value) when is_integer(value), do: value * 1.0
  defp to_score(true), do: 1.0
  defp to_score(false), do: 0.0

  defp to_score(value) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {score, ""} -> score
      _ -> 0.0
    end
  end

  defp to_score(_), do: 0.0

  # bool(x), as Python reads a JSON value.
  defp truthy?(value) when value in [nil, false, 0, "", []], do: false
  defp truthy?(value) when is_float(value), do: value != 0.0
  defp truthy?(%Object{} = object), do: Object.keys(object) != []
  defp truthy?(_), do: true

  # str(x or ""): a JSON value as Python prints it.
  defp missing_text(value) do
    if truthy?(value) do
      case value do
        text when is_binary(text) -> text
        true -> "True"
        other -> python_str(other)
      end
    else
      ""
    end
  end

  defp python_str(value) when is_list(value) or is_struct(value, Object),
    do: ActorBox.Settings.Validators.py_repr(value)

  defp python_str(value), do: ActorBox.Settings.Validators.py_str(value)

  defp py_strip(text), do: String.trim(text)

  ## After a reload (_reconcile_stale_goal_status)

  @doc "The last goal status in the log of `conv_dir`, or nil."
  def last_status(conv_dir) do
    conv_dir
    |> EventLog.files()
    |> Enum.reverse()
    |> Enum.find_value(fn {_idx, _id, path} ->
      with {:ok, raw} <- File.read(path),
           {:ok, %Object{} = event} <- PyJSON.decode(raw),
           "ConversationStateUpdateEvent" <- Object.get(event, "kind"),
           "goal" <- Object.get(event, "key") do
        case Object.get(event, "value") do
          %Object{} = value -> value
          _ -> :none
        end
      else
        _ -> nil
      end
    end)
    |> case do
      :none -> nil
      value -> value
    end
  end

  @doc """
  A goal status left `active` with no loop going (the server stopped or the
  conversation closed meanwhile): the state update to log, marking it
  `interrupted` with no verdict, or nil.
  """
  def stale_update(conv_dir) do
    with false <- active?(conv_dir),
         %Object{} = last <- last_status(conv_dir),
         true <- Object.get(last, "active") == true do
      value =
        last
        |> Object.put("active", false)
        |> Object.put("status", "interrupted")
        |> Object.put("verdict", nil)

      EventLog.state_update("goal", value)
    else
      _ -> nil
    end
  end
end
