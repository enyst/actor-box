defmodule ActorBox.Inbox.Judge do
  @moduledoc """
  The resolution judge (the SDK's `conversation/resolution.py` and the
  server's `resolution_judge.py`): whether a finished turn leaves anything
  for the user.

  The model answers seven narrow yes/no judgments (`questions/0`) in one
  JSON object, and code combines them into a verdict (`verdict/1`). It runs
  on the saved `resolution_judge` LLM profile, which is created on first use
  as a copy of the conversation's own LLM (`model/2`), with its own timeout
  (60 s) and one attempt, through chat completions (`LLM.acompletion`) for
  any model.

  A state is `%{request:, reply:, actions:, task:, earlier:}` (`ResolutionState`).
  """

  import Bitwise

  alias ActorBox.Cipher
  alias ActorBox.Config
  alias ActorBox.LLM.Call
  alias ActorBox.LLM.Client
  alias ActorBox.Profiles.LLMStore
  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model
  alias ActorBox.Settings.Store

  @profile "resolution_judge"
  @timeout 60
  @likely 0.5
  @auto_resolve 0.85
  @hand_off_ceiling 0.2
  @text_limit 4000
  @context_limit 1000
  @actions_limit 20
  @earlier_kept 5

  @context "`request` is the user's last message to a coding agent and `reply` is " <>
             "the agent's final message for that turn; `actions` lists what the agent " <>
             "did. `task` is the message the conversation started with and `earlier` " <>
             "the user's requests in between, oldest first. Something the user " <>
             "already took on themselves, or said is not needed, in `request` or " <>
             "`earlier`, is not left for them. "

  @questions [
    {"handled",
     @context <>
       "Do `reply` and `actions` show that what `request` asked for was done " <>
       "or answered? A `request` that asks for nothing, such as news " <>
       "(\"merged\", \"deployed\") or thanks, is handled by acknowledging it, and " <>
       "an emoji reaction in `actions` acknowledges it even with no `reply`.",
     {"The agent did or answered what was asked, in full, or the " <>
        "request asked for nothing and the agent acknowledged it.",
      "Part of the request is missing, the agent stopped early, or " <>
        "it only explained what it would do."}},
    {"task_done",
     @context <>
       "`task` and `earlier` say what the conversation as a whole is for. " <>
       "Is all of it done now, including parts planned for later, with no " <>
       "step the agent promised still pending? Doing one part now, as " <>
       "asked, leaves the parts planned for later open.",
     {"Nothing from the task or earlier requests is left undone, or " <>
        "the user dropped what is left.",
      "A part of the task, even one planned for later, an earlier " <>
        "request, or a step the agent said it would take next is " <>
        "still open."}},
    {"asks_user",
     @context <>
       "Does `reply` ask the user a substantive question, one the agent " <>
       "needs answered to go on, even when worded without a question mark?",
     {"It asks for information, a preference or a decision the " <>
        "agent cannot make on its own.",
      "It asks nothing, or only offers more help or to continue " <>
        "(\"Anything else?\", \"Tell me when you're ready for the " <>
        "next one\")."}},
    {"hands_off_review",
     @context <>
       "Does `reply` hand the user a change to review, approve or merge, " <>
       "such as a pull request that is ready for review?",
     {"The reply waits for the user to review, approve or merge.",
      "Nothing is handed over, or the user already said they will " <>
        "take it from here or that nothing more is needed."}},
    {"offers_choice",
     @context <> "Does `reply` lay out options and leave the choice to the user?", nil},
    {"asks_to_check",
     @context <> "Does `reply` ask the user to try, test or verify something themselves?", nil},
    {"reports_problem",
     @context <>
       "Does `reply` report a failure, an error or a blocker that is still unresolved?", nil}
  ]

  # What the user owes when each hand-off judgment holds, in the order
  # `max` breaks ties by.
  @owed [
    {"asks_user", "answer"},
    {"hands_off_review", "review"},
    {"offers_choice", "decide"},
    {"asks_to_check", "check"},
    {"reports_problem", "check"}
  ]
  @needs_user ~w(asks_user hands_off_review offers_choice asks_to_check)

  @system "You judge conversations between a user and a coding agent. Answer each " <>
            "question about the given state. Reply with one JSON object and nothing " <>
            "else."

  @doc "`EARLIER_REQUESTS_KEPT`."
  def earlier_kept, do: @earlier_kept

  @doc "The judgments' names, in order (`RESOLUTION_QUESTIONS`)."
  def questions, do: Enum.map(@questions, &elem(&1, 0))

  @doc """
  `make_resolution_judge(...)(state)`: `{:ok, verdict}`, `{:ok, nil}` when
  there is no LLM to judge with, or `{:error, message}` when the call or
  its answer failed. `llm` is the conversation's agent LLM (its plaintext
  dump); `id` the conversation's id, for the call context.
  """
  def judge(nil, _id, _state), do: {:ok, nil}

  def judge(%Object{} = llm, id, state) do
    with {:ok, model} <- model(llm, id) do
      call = %Call{
        llm: model,
        messages: [
          %{role: "system", content: [%{type: "text", text: @system, cache_prompt: false}]},
          %{role: "user", content: [%{type: "text", text: prompt(state), cache_prompt: false}]}
        ],
        tools: [],
        completion: true,
        context: %{session_id: id, prompt_cache_key: id}
      }

      case Client.generate(call) do
        {:ok, response, _info, _metered} ->
          with {:ok, judgments} <- parse(to_string(response.content || "")) do
            {:ok, verdict(judgments)}
          end

        {:error, error} ->
          {:error, Exception.message(error)}
      end
    end
  end

  # resolution_judge: the saved profile, made from the agent's LLM when
  # there is none yet; the judge's own timeout and retry on top.
  defp model(llm, _id) do
    store = LLMStore.new(Store.default_dir())
    cipher = Cipher.from_config(Config.current())

    loaded =
      case LLMStore.load(store, @profile, cipher) do
        :not_found -> copy(store, llm, cipher)
        {:error, :not_found} -> copy(store, llm, cipher)
        {:ok, model} -> {:ok, Model.dump(model, :plaintext)}
        {:error, reason} -> {:error, "the #{@profile} profile: #{inspect(reason)}"}
      end

    with {:ok, model} <- loaded do
      {:ok,
       model
       |> Object.put("usage_id", @profile)
       |> Object.put("timeout", @timeout)
       # The LLM's own retries off; the decision model's retry is for its
       # own errors, which the LLM path never raises: one attempt.
       |> Object.put("num_retries", 0)
       # LLM.acompletion streams only with a token callback.
       |> Object.put("stream", false)}
    end
  end

  defp copy(store, llm, cipher) do
    copy = Object.put(llm, "usage_id", @profile)

    with {:ok, model} <- Model.validate("LLM", copy),
         :ok <- LLMStore.save(store, @profile, model, include_secrets: true, cipher: cipher) do
      {:ok, copy}
    else
      error -> {:error, "the #{@profile} profile: #{inspect(error)}"}
    end
  end

  ## The prompt

  @doc "`_llm_prompt(state.as_state(), RESOLUTION_QUESTIONS)`."
  def prompt(state) do
    shape =
      %Object{
        pairs:
          for(
            name <- questions(),
            do: {name, PyJSON.object(probability: "<0..1, probability the answer is yes>")}
          )
      }

    lines =
      ["State:", dumps(as_state(state), 1), "", "Questions:"] ++
        for(
          {name, instructions, criteria} <- @questions,
          do: "- #{name}: #{spec(instructions, criteria)}"
        ) ++
        ["", "Reply as JSON shaped like:", dumps(shape, 1)]

    Enum.join(lines, "\n")
  end

  defp as_state(state) do
    PyJSON.object(
      task: clip(state[:task], @context_limit),
      earlier:
        (state[:earlier] || [])
        |> Enum.take(-@earlier_kept)
        |> Enum.map(&clip(&1, @context_limit)),
      request: clip(state[:request], @text_limit),
      reply: clip(state[:reply], @text_limit),
      actions: Enum.take(state[:actions] || [], -@actions_limit)
    )
  end

  # Question.model_dump(exclude_none=True), as json.dumps writes it.
  defp spec(instructions, nil),
    do: dumps(PyJSON.object(instructions: instructions, type: "noul"), nil)

  defp spec(instructions, {yes, no}),
    do:
      dumps(
        PyJSON.object(
          instructions: instructions,
          type: "noul",
          criteria: PyJSON.object(true: yes, false: no)
        ),
        nil
      )

  # Keep the end of a long text: a reply says there how the turn ended.
  # Python counts code points, not graphemes (a decomposed accent is two).
  defp clip(nil, _limit), do: nil

  defp clip(text, limit) do
    chars = String.codepoints(text)

    if length(chars) <= limit,
      do: text,
      else: IO.iodata_to_binary(["…" | Enum.take(chars, -(limit - 1))])
  end

  # json.dumps(value, ensure_ascii=False, indent=indent): `indent` nil is
  # one line, `", "` and `": "`.
  defp dumps(value, indent), do: value |> dump(indent, 0) |> IO.iodata_to_binary()

  defp dump(%Object{pairs: []}, _indent, _level), do: "{}"
  defp dump([], _indent, _level), do: "[]"

  defp dump(%Object{pairs: pairs}, nil, _level),
    do: [
      ?{,
      Enum.map_intersperse(pairs, ", ", fn {k, v} ->
        [PyJSON.encode!(k), ": ", dump(v, nil, 0)]
      end),
      ?}
    ]

  defp dump(list, nil, _level) when is_list(list),
    do: [?[, Enum.map_intersperse(list, ", ", &dump(&1, nil, 0)), ?]]

  defp dump(%Object{pairs: pairs}, indent, level) do
    inner = String.duplicate(" ", indent * (level + 1))

    [
      "{\n",
      Enum.map_intersperse(pairs, ",\n", fn {k, v} ->
        [inner, PyJSON.encode!(k), ": ", dump(v, indent, level + 1)]
      end),
      "\n",
      String.duplicate(" ", indent * level),
      "}"
    ]
  end

  defp dump(list, indent, level) when is_list(list) do
    inner = String.duplicate(" ", indent * (level + 1))

    [
      "[\n",
      Enum.map_intersperse(list, ",\n", &[inner, dump(&1, indent, level + 1)]),
      "\n",
      String.duplicate(" ", indent * level),
      "]"
    ]
  end

  defp dump(value, _indent, _level), do: PyJSON.encode!(value)

  ## The answer

  @doc """
  `_parse_llm_answers`: each judgment's probability from the first `{`
  to the last `}` of the reply; a missing or unreadable one is 0.
  """
  def parse(text) do
    case Regex.run(~r/\{.*\}/su, text) do
      nil ->
        {:error, "ValueError: The LLM judge did not reply with JSON"}

      [json] ->
        case PyJSON.decode(json) do
          {:ok, %Object{} = data} ->
            {:ok,
             for name <- questions(), into: %{} do
               raw =
                 case Object.get(data, name) do
                   %Object{} = raw -> Object.get(raw, "probability")
                   _ -> nil
                 end

               {name, unit(raw)}
             end}

          {:ok, _} ->
            {:error, "AttributeError: the judge's JSON is not an object"}

          {:error, error} ->
            {:error, "JSONDecodeError: #{inspect(error)}"}
        end
    end
  end

  # _unit: float(value) clamped to [0, 1]; anything float() refuses is 0.
  defp unit(value) when is_boolean(value), do: if(value, do: 1.0, else: 0.0)
  defp unit(value) when is_number(value), do: value |> Kernel.*(1.0) |> max(0.0) |> min(1.0)

  defp unit(value) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {number, ""} -> unit(number)
      _ -> 0.0
    end
  end

  defp unit(_value), do: 0.0

  @doc """
  `verdict_from_judgments`: `%{probability:, owed:, judgments:}`. Resolved
  (`owed` "nothing") when the request and the whole task are done (both at
  least 0.85) and every hand-off stays below 0.2.
  """
  def verdict(judgments) do
    get = &Map.get(judgments, &1, 0.0)
    done = min(get.("handled"), get.("task_done"))

    {name, owed_for} =
      Enum.reduce(@owed, nil, fn {name, owed}, best ->
        case best do
          {best_name, _} when best_name != nil ->
            if get.(name) > get.(best_name), do: {name, owed}, else: best

          _ ->
            {name, owed}
        end
      end)

    hand_off = get.(name)

    owed =
      cond do
        hand_off >= @likely -> owed_for
        done < @auto_resolve -> "unfinished"
        hand_off >= @hand_off_ceiling -> "unclear"
        true -> "nothing"
      end

    %{probability: min(done, 1.0 - hand_off), owed: owed, judgments: judgments}
  end

  @doc "`ResolutionVerdict.needs_user`."
  def needs_user?(%{judgments: judgments}),
    do: Enum.any?(@needs_user, &(Map.get(judgments, &1, 0.0) >= @likely))

  @doc "`ResolutionVerdict.resolved`."
  def resolved?(%{owed: owed}), do: owed == "nothing"

  @doc "`ResolutionVerdict.note`: `0.93 nothing` style."
  def note(%{probability: probability, owed: owed}), do: "#{two_places(probability)} #{owed}"

  @doc """
  `f"{x:.2f}"` for a number from 0 up: the float's exact binary value
  rounded half to even, as Python rounds it (0.855 is 0.85).
  """
  def two_places(x) do
    <<0::1, exp::11, frac::52>> = <<x * 1.0::float>>
    {mantissa, e} = if exp == 0, do: {frac, -1074}, else: {frac + (1 <<< 52), exp - 1075}

    {num, den} =
      if e >= 0, do: {mantissa * (1 <<< e) * 100, 1}, else: {mantissa * 100, 1 <<< -e}

    q = div(num, den)
    r = rem(num, den)

    q =
      cond do
        2 * r > den -> q + 1
        2 * r == den -> q + rem(q, 2)
        true -> q
      end

    "#{div(q, 100)}." <> String.pad_leading(Integer.to_string(rem(q, 100)), 2, "0")
  end
end
