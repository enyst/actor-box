defmodule ActorBox.IntelligentUI do
  @moduledoc """
  The intelligent interface (`intelligent_ui.py` and
  `intelligent_ui_router.py`): the experimental feature `intelligent_ui`,
  the helper model the user picks under its switch (a saved LLM profile)
  with a daily spending limit, its test call, and suggested replies.

  `ask/5` makes one stateless call on the helper's profile and returns its
  text, or nil when the niceties should not show: the feature is off, no
  helper is picked, today's limit is spent, or the helper keeps failing. It
  never falls back to the conversation's own model. Each call's cost goes in
  a small ledger next to the settings (`helper-usage.json`), which the limit
  and the settings route read.

  Every route answers 404 while the feature is off, before anything else is
  checked. Not ported: the board summaries (`summarize_turn`), which wait
  for projects. A model's typical cost (`cost_per_use`) is known only for
  the models in the recorded features table, where Python reads LiteLLM's
  whole price list.
  """

  use Agent

  require Logger

  alias ActorBox.{Cipher, Config, PyJSON, Requests}
  alias ActorBox.Conversations.{API, EventLog, Lifecycle}
  alias ActorBox.Conversations.Store, as: ConvStore
  alias ActorBox.LLM.{Call, Client, Error, Features, Metrics}
  alias ActorBox.Profiles.LLMStore
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.{Experimental, Model, Store}

  @off_detail "The intelligent interface is turned off"
  @usage_prefix "helper"
  @timeout 30
  @failures_before_hold 2
  @hold_retry_after_s 600
  @ledger_file "helper-usage.json"
  @days_kept 7
  @typical_input 900
  @typical_output 80

  @replies_system "You suggest what the user might send next to an AI coding agent, after the agent's latest reply. Give at most three short replies, each under 60 characters, in the user's own voice: answers to a question the agent asked, or the natural next step. One reply per line, no numbering, no quotes. If the agent offered options, the first lines are those options. Return nothing if no reply would help."
  @reply_max_length 80
  @replies_kept 3
  @events_read 400
  @cache_size 256

  @goal_sender "goal"
  @conversation_sender_prefix "conversation:"
  @awareness_prefixes [
    "[Message from the user in ",
    "[Reaction from the user in ",
    "[Reply in ",
    "[Paused by the user: "
  ]

  ## The replies cache and the ledger's lock

  @doc false
  def start_link(_opts),
    do:
      Agent.start_link(fn -> %{replies: %{}, order: :queue.new(), flights: %{}} end,
        name: __MODULE__
      )

  # The cached replies for `key`, or the right to ask the helper for them
  # (`:ask`), or `{:wait, ref}` when another request is asking already: it
  # sends `{ref, replies_or_nil}` when done. (Python asks once per request;
  # sharing the call spends the helper once per agent message.)
  defp claim(key) do
    ref = make_ref()
    me = self()

    Agent.get_and_update(__MODULE__, fn state ->
      cond do
        Map.has_key?(state.replies, key) ->
          {{:cached, Map.fetch!(state.replies, key)}, state}

        Map.has_key?(state.flights, key) ->
          {asker, waiters} = state.flights[key]
          {{:wait, ref, asker}, put_in(state.flights[key], {asker, [{me, ref} | waiters]})}

        true ->
          {:ask, put_in(state.flights[key], {me, []})}
      end
    end)
  end

  # The asking request is done: cache what it got (nothing when the helper
  # gave nothing) and hand it to the requests that waited.
  defp land(key, replies) do
    waiters =
      Agent.get_and_update(__MODULE__, fn state ->
        {{_asker, waiters}, flights} = Map.pop(state.flights, key, {nil, []})
        state = %{state | flights: flights}

        state =
          if replies == nil do
            state
          else
            order =
              if Map.has_key?(state.replies, key),
                do: state.order,
                else: :queue.in(key, state.order)

            evict(Map.put(state.replies, key, replies), order, state)
          end

        {waiters, state}
      end)

    for {pid, ref} <- waiters, do: send(pid, {ref, replies})
    :ok
  end

  # The asking request died (its client went away): its flight is dropped,
  # so a waiter can ask in its place.
  defp drop_flight(key, asker) do
    Agent.update(__MODULE__, fn state ->
      case state.flights do
        %{^key => {^asker, _}} -> %{state | flights: Map.delete(state.flights, key)}
        _ -> state
      end
    end)
  end

  @doc false
  def shared_replies(key, compute) do
    case claim(key) do
      {:cached, replies} ->
        replies

      {:wait, ref, asker} ->
        monitor = Process.monitor(asker)

        receive do
          {^ref, replies} ->
            Process.demonitor(monitor, [:flush])
            replies

          {:DOWN, ^monitor, :process, _, _} ->
            drop_flight(key, asker)
            shared_replies(key, compute)
        end

      :ask ->
        replies =
          try do
            compute.()
          rescue
            error ->
              land(key, nil)
              reraise error, __STACKTRACE__
          end

        land(key, replies)
        replies
    end
  end

  # An OrderedDict of 256: a new key goes last, the oldest goes first.
  defp evict(map, order, state) do
    if map_size(map) > @cache_size do
      {{:value, oldest}, order} = :queue.out(order)
      evict(Map.delete(map, oldest), order, state)
    else
      %{state | replies: map, order: order}
    end
  end

  # HelperLedger._lock: one writer at a time in this process.
  defp with_ledger_lock(fun), do: :global.trans({__MODULE__.Ledger, self()}, fun, [node()])

  ## The routes

  @doc "GET /api/settings/intelligent-ui."
  def get, do: gated(fn -> current() |> respond() end)

  @doc "PATCH /api/settings/intelligent-ui."
  def update(body), do: gated(fn -> do_update(body) end)

  @doc "POST /api/settings/intelligent-ui/test."
  def test do
    gated(fn ->
      reply =
        ask(
          "test",
          "You check that a model answers. Reply with the single word: ready",
          "Are you there?",
          5,
          true
        )

      with {:ok, settings} <- current() do
        {:json, 200, PyJSON.object(ok: reply != nil, settings: settings)}
      end
    end)
  end

  @doc "POST /api/conversations/{conversation_id}/suggested-replies."
  def suggested_replies(conversation_id, principal) do
    gated(fn ->
      case API.uuid(conversation_id, ["path", "conversation_id"]) do
        {:ok, hex} ->
          # get_event_service: the conversation is found (woken) under its
          # lock; the log is read and the helper asked after, outside it, so
          # a slow helper never holds up the conversation.
          found =
            Lifecycle.with_service(
              hex,
              principal,
              fn _entry -> :found end,
              {:json, 404,
               PyJSON.object(detail: "Conversation not found: #{ConvStore.dashed(hex)}")}
            )

          if found == :found, do: replies_for(hex), else: found

        {:error, errors} ->
          Requests.unprocessable(errors)
      end
    end)
  end

  defp gated(fun) do
    case enabled?() do
      {:ok, true} -> fun.()
      {:ok, false} -> {:json, 404, PyJSON.object(detail: @off_detail)}
      {:error, response} -> response
    end
  end

  # feature_enabled_now: the host's switches in a runtime, else the saved
  # ones; a settings file that cannot be read counts as off.
  defp enabled? do
    case Experimental.host_features() do
      %{} = host ->
        {:ok, Map.get(host, "intelligent_ui", false)}

      nil ->
        case Store.load(settings_store()) do
          {:ok, nil} ->
            {:ok, false}

          {:ok, settings} ->
            {:ok,
             Object.get(Model.get(settings, "experimental_features"), "intelligent_ui", false) ==
               true}

          {:error, {:refused, message}} ->
            {:error, {:unhandled, message}}

          {:error, _} ->
            {:ok, false}
        end
    end
  end

  defp respond({:ok, response}), do: {:json, 200, response}
  defp respond({:error, response}), do: response

  defp do_update(body) do
    case Requests.body("IntelligentUIUpdate", body) do
      {:errors, errors} ->
        Requests.unprocessable(errors)

      {:error, response} ->
        response

      {:ok, request} ->
        set = fn key -> match?(%Object{}, body) and Object.has_key?(body, key) end
        picked = Model.get(request, "helper_profile")

        changes =
          [
            if(set.("helper_profile"), do: {"helper_profile", picked}),
            if(set.("daily_limit") and Model.get(request, "daily_limit") != nil,
              do: {"daily_limit", Model.get(request, "daily_limit") * 1.0}
            )
          ]
          |> Enum.reject(&is_nil/1)

        with :ok <- known_profile(picked) do
          apply_changes(changes)
        end
    end
  end

  defp known_profile(nil), do: :ok

  defp known_profile(name) do
    with {:ok, names} <- profile_names() do
      if MapSet.member?(names, name),
        do: :ok,
        else: {:json, 422, PyJSON.object(detail: "No saved LLM profile named #{py_repr(name)}")}
    end
  end

  defp apply_changes(changes) do
    parent = self()

    result =
      Store.update(settings_store(), fn settings ->
        iui = Model.get(settings, "intelligent_ui")
        previous = Model.get(iui, "helper_profile")
        iui = Enum.reduce(changes, iui, fn {key, value}, acc -> Model.put(acc, key, value) end)
        send(parent, {:switched, Model.get(iui, "helper_profile") != previous})
        Model.put(settings, "intelligent_ui", iui)
      end)

    switched =
      receive do
        {:switched, switched} -> switched
      after
        0 -> false
      end

    case result do
      {:ok, _} ->
        if switched, do: forget_failures()
        current() |> respond()

      {:error, {:refused, _}} ->
        {:json, 409,
         PyJSON.object(detail: "Settings file is corrupted or encrypted with a different key")}

      {:error, reason} ->
        {:unhandled, "#{:file.format_error(reason)}: '#{Store.path(settings_store())}'"}
    end
  end

  ## The response

  defp current do
    with {:ok, settings} <- load_settings(),
         {:ok, choices} <- choices() do
      {:ok, describe(Model.get(settings, "intelligent_ui"), read_ledger(), choices)}
    end
  end

  defp load_settings do
    case Store.load(settings_store()) do
      {:ok, nil} ->
        {:ok, elem(Model.default(), 1)}

      {:ok, settings} ->
        {:ok, settings}

      {:error, {:refused, message}} ->
        {:error, {:unhandled, message}}

      {:error, reason} ->
        {:error, {:unhandled, "#{:file.format_error(reason)}: '#{Store.path(settings_store())}'"}}
    end
  end

  # Every saved LLM profile, cheapest typical use first (unknown prices
  # last), then by name.
  defp choices do
    case LLMStore.list_summaries(profile_store()) do
      {:ok, summaries} ->
        summaries
        |> Enum.map(fn s ->
          model = if is_binary(s.model), do: s.model, else: ""
          %{profile: to_string(s.name), model: model, cost: cost_per_use(model)}
        end)
        |> Enum.sort_by(&{&1.cost == nil, &1.cost || 0.0, &1.profile})
        |> then(&{:ok, &1})

      {:error, {_, message}} ->
        {:error, {:unhandled, message}}
    end
  end

  defp profile_names do
    case choices() do
      {:ok, choices} -> {:ok, MapSet.new(choices, & &1.profile)}
      {:error, response} -> {:error, response}
    end
  end

  defp describe(iui, usage, choices) do
    by_name = Map.new(choices, &{&1.profile, &1})
    now = DateTime.utc_now()
    {status, profile} = helper_state(iui, usage, MapSet.new(Map.keys(by_name)), now)
    choice = if profile, do: Map.get(by_name, profile)
    today = local_today()
    {day_cost, day_uses} = day(usage, today)
    {week_cost, week_uses} = week(usage, today)

    PyJSON.object(
      helper:
        PyJSON.object(
          profile: profile,
          model: choice && choice.model,
          status: status,
          cost_per_use: choice && choice.cost
        ),
      daily_limit: Model.get(iui, "daily_limit") * 1.0,
      spend:
        PyJSON.object(
          today_cost: day_cost,
          today_uses: day_uses,
          week_cost: week_cost,
          week_uses: week_uses,
          last_ok_at: iso(usage.last_ok_at),
          last_error: usage.last_error,
          last_error_at: iso(usage.last_error_at)
        ),
      choices:
        Enum.map(
          choices,
          &PyJSON.object(profile: &1.profile, model: &1.model, cost_per_use: &1.cost)
        )
    )
  end

  # helper_state.
  defp helper_state(iui, usage, profiles, now) do
    profile = Model.get(iui, "helper_profile")

    status =
      cond do
        profile == nil -> "off"
        not MapSet.member?(profiles, profile) -> "missing"
        held?(usage, now) -> "failing"
        elem(day(usage, local_today()), 0) >= Model.get(iui, "daily_limit") -> "paused"
        true -> "ready"
      end

    {status, profile}
  end

  defp held?(usage, now) do
    usage.failures >= @failures_before_hold and usage.last_error_at != nil and
      DateTime.diff(now, usage.last_error_at, :microsecond) < @hold_retry_after_s * 1_000_000
  end

  @doc """
  `cost_per_use`: a typical nicety's cost on `model` (900 tokens in, 80
  out), in US dollars, from the recorded price table; nil when unknown.
  """
  def cost_per_use(model) do
    case Features.prices(model) do
      %Object{} = prices ->
        input = Object.get(prices, "input_cost_per_token")
        output = Object.get(prices, "output_cost_per_token")

        if is_number(input) and is_number(output),
          do: input * @typical_input + output * @typical_output

      _ ->
        nil
    end
  end

  ## Asking the helper

  @doc """
  `ask_helper`: one stateless call on the helper's profile, or nil when the
  niceties should not show. Never raises. `force` skips the failure hold
  (a test call).
  """
  def ask(purpose, system, user, max_output_tokens \\ 200, force \\ false) do
    with {:ok, iui} <- settings_in_effect(),
         profile when is_binary(profile) <- Model.get(iui, "helper_profile"),
         now = DateTime.utc_now(),
         usage = read_ledger(),
         {:ok, names} <- profile_names(),
         {status, _} <- helper_state(iui, usage, names, now),
         true <- status == "ready" or (status == "failing" and force) do
      case call(profile, purpose, system, user, max_output_tokens) do
        {:ok, text, cost} ->
          record_success(cost, local_date(now), DateTime.utc_now())
          if text == "", do: nil, else: text

        {:error, message} ->
          Logger.warning("Helper call for #{purpose} failed: #{message}")
          record_failure(message, DateTime.utc_now())
          nil
      end
    else
      _ -> nil
    end
  end

  defp settings_in_effect do
    with {:ok, true} <- enabled?(),
         {:ok, %Model{} = settings} <- Store.load(settings_store()) do
      {:ok, Model.get(settings, "intelligent_ui")}
    else
      {:ok, nil} -> {:ok, Model.get(elem(Model.default(), 1), "intelligent_ui")}
      _ -> nil
    end
  end

  defp call(profile, purpose, system, user, max_output_tokens) do
    case LLMStore.load(profile_store(), profile, cipher()) do
      {:ok, llm} ->
        llm =
          llm
          |> Model.dump(:plaintext)
          |> Object.put("usage_id", "#{@usage_prefix}:#{purpose}")
          |> Object.put("timeout", @timeout)
          |> Object.put("num_retries", 1)
          |> Object.put("max_output_tokens", max_output_tokens)
          # LLM.generate streams only with a token callback.
          |> Object.put("stream", false)

        call = %Call{
          llm: llm,
          messages: [
            %{role: "system", content: [%{type: "text", text: system, cache_prompt: false}]},
            %{role: "user", content: [%{type: "text", text: user, cache_prompt: false}]}
          ],
          tools: [],
          sync: true
        }

        case Client.generate(call) do
          {:ok, response, _info, metered} ->
            {:ok, response.content |> to_string() |> String.trim(), cost(llm, metered)}

          {:error, %Error{} = error} ->
            {:error, short_error(error.message, Error.code(error))}
        end

      {:error, reason} ->
        {:error, short_error(load_error(reason))}
    end
  end

  defp load_error({_, message}) when is_binary(message), do: message
  defp load_error(reason), do: inspect(reason)

  # response.metrics.accumulated_cost: every answered attempt's cost.
  defp cost(llm, metered) do
    usage_id = Object.get(llm, "usage_id")
    stats = PyJSON.object(usage_to_metrics: %Object{})

    stats =
      Enum.reduce(metered, stats, fn {response, info}, stats ->
        Metrics.record(stats, llm, response, Map.put(info, :max_input_tokens, nil))
      end)

    case stats |> Object.get("usage_to_metrics") |> Object.get(usage_id) do
      %Object{} = metrics -> (Object.get(metrics, "accumulated_cost") || 0.0) * 1.0
      _ -> 0.0
    end
  end

  @error_prefix ~r/^(?:[\w.]*(?:Error|Exception)\s*[:-]\s*)+/u
  @request_id ~r/\s*\(request_id:[^)]*\)/u

  @doc "`short_error`: the provider's own sentence, one line, at most 160 characters."
  def short_error(text, class \\ "Exception") do
    text = Regex.replace(@request_id, text |> String.split() |> Enum.join(" "), "")
    text = Regex.replace(@error_prefix, text, "")
    text = if text == "", do: class, else: text

    if String.length(text) <= 160,
      do: text,
      else: String.slice(text, 0, 159) <> "…"
  end

  ## The ledger

  defmodule Usage do
    @moduledoc false
    defstruct days: [], last_ok_at: nil, last_error: nil, last_error_at: nil, failures: 0
  end

  defp ledger_path, do: Path.join(Store.default_dir(), @ledger_file)

  defp read_ledger do
    with {:ok, raw} <- File.read(ledger_path()),
         {:ok, %Object{} = data} <- PyJSON.decode(raw),
         {:ok, usage} <- parse_usage(data) do
      usage
    else
      {:error, :enoent} ->
        %Usage{}

      _ ->
        Logger.warning("Unreadable helper ledger #{ledger_path()}; starting over")
        %Usage{}
    end
  end

  defp parse_usage(data) do
    with {:ok, days} <- parse_days(Object.get(data, "days", %Object{})),
         {:ok, ok_at} <- parse_time(Object.get(data, "last_ok_at")),
         {:ok, error_at} <- parse_time(Object.get(data, "last_error_at")),
         error when is_binary(error) or is_nil(error) <- Object.get(data, "last_error"),
         failures when is_integer(failures) <- Object.get(data, "failures", 0) do
      {:ok,
       %Usage{
         days: days,
         last_ok_at: ok_at,
         last_error: error,
         last_error_at: error_at,
         failures: failures
       }}
    else
      _ -> :error
    end
  end

  defp parse_days(%Object{pairs: pairs}) do
    Enum.reduce_while(pairs, {:ok, []}, fn {key, value}, {:ok, acc} ->
      with {:ok, _} <- Date.from_iso8601(key),
           %Object{} <- value,
           cost when is_number(cost) <- Object.get(value, "cost", 0.0),
           uses when is_integer(uses) <- Object.get(value, "uses", 0) do
        {:cont, {:ok, acc ++ [{key, {cost * 1.0, uses}}]}}
      else
        _ -> {:halt, :error}
      end
    end)
  end

  defp parse_days(_), do: :error

  defp parse_time(nil), do: {:ok, nil}

  defp parse_time(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, time, _} -> {:ok, time}
      _ -> :error
    end
  end

  defp parse_time(_), do: :error

  defp day(%Usage{days: days}, today) do
    case List.keyfind(days, Date.to_iso8601(today), 0) do
      {_, value} -> value
      nil -> {0.0, 0}
    end
  end

  defp week(%Usage{days: days}, today) do
    first = Date.add(today, -(@days_kept - 1))

    days
    |> Enum.filter(fn {key, _} -> Date.compare(Date.from_iso8601!(key), first) != :lt end)
    |> Enum.reduce({0.0, 0}, fn {_, {cost, uses}}, {c, u} -> {c + cost, u + uses} end)
  end

  defp record_success(cost, today, now) do
    with_ledger_lock(fn ->
      usage = read_ledger()
      key = Date.to_iso8601(today)
      {day_cost, day_uses} = day(usage, today)
      first = Date.add(today, -(@days_kept - 1))

      days =
        usage.days
        |> List.keystore(key, 0, {key, {day_cost + cost, day_uses + 1}})
        |> Enum.filter(fn {k, _} -> Date.compare(Date.from_iso8601!(k), first) != :lt end)

      write_ledger(%{usage | days: days, last_ok_at: now, failures: 0, last_error: nil})
    end)
  end

  defp record_failure(error, now) do
    with_ledger_lock(fn ->
      usage = read_ledger()

      write_ledger(%{
        usage
        | failures: usage.failures + 1,
          last_error: error,
          last_error_at: now
      })
    end)
  end

  # forget_failures: a newly picked helper starts clean; spend stays.
  defp forget_failures do
    with_ledger_lock(fn ->
      usage = read_ledger()

      if usage.failures != 0 or usage.last_error not in [nil, ""],
        do: write_ledger(%{usage | failures: 0, last_error: nil, last_error_at: nil})
    end)
  end

  # HelperUsage.model_dump_json, replaced atomically.
  defp write_ledger(%Usage{} = usage) do
    days =
      PyJSON.object(
        Enum.map(usage.days, fn {k, {c, u}} -> {k, PyJSON.object(cost: c, uses: u)} end)
      )

    json =
      PyJSON.encode_pydantic!(
        PyJSON.object(
          days: days,
          last_ok_at: iso(usage.last_ok_at),
          last_error: usage.last_error,
          last_error_at: iso(usage.last_error_at),
          failures: usage.failures
        )
      )

    dir = Path.dirname(ledger_path())
    File.mkdir_p!(dir)
    tmp = Path.join(dir, ".helper-usage-#{System.unique_integer([:positive])}")
    File.write!(tmp, json)
    File.rename!(tmp, ledger_path())
  end

  # pydantic's datetime: microseconds only when there are some, UTC as Z.
  defp iso(nil), do: nil

  defp iso(%DateTime{} = time) do
    time = DateTime.shift_zone!(time, "Etc/UTC")

    case time.microsecond do
      {0, _} -> time |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      {us, _} -> %{time | microsecond: {us, 6}} |> DateTime.to_iso8601()
    end
  end

  # `now.astimezone().date()`: the server's local date.
  defp local_today, do: local_date(DateTime.utc_now())

  defp local_date(%DateTime{} = utc) do
    {{y, m, d}, _} =
      utc
      |> DateTime.to_unix()
      |> Kernel.+(62_167_219_200)
      |> :calendar.gregorian_seconds_to_datetime()
      |> :calendar.universal_time_to_local_time()

    Date.new!(y, m, d)
  end

  ## Suggested replies

  defp replies_for(hex) do
    case hex |> newest_first() |> last_exchange() do
      nil ->
        {:json, 200, replies_answer([], nil, nil)}

      {event, reply, request} ->
        event_id = Object.get(event, "id")
        key = {ConvStore.dashed(hex), event_id}

        replies =
          shared_replies(key, fn ->
            user = "The agent's latest reply:\n#{last_chars(reply, 4000)}"

            user =
              if request,
                do: "The user's request:\n#{last_chars(request, 2000)}\n\n#{user}",
                else: user

            case ask("replies", @replies_system, user) do
              nil -> nil
              text -> parse_replies(text)
            end
          end)

        if replies == nil do
          {:json, 200, replies_answer([], event_id, nil)}
        else
          with {:ok, current} <- current() do
            {:json, 200, replies_answer(replies, event_id, Object.get(current, "helper"))}
          else
            {:error, response} -> response
          end
        end
    end
  end

  # scan_events: the log newest first, each file read only when reached;
  # unreadable files skipped.
  defp newest_first(hex) do
    Path.join(ConvStore.dir(), hex)
    |> EventLog.files()
    |> Enum.reverse()
    |> Stream.flat_map(fn {_idx, _id, path} ->
      with {:ok, raw} <- File.read(path),
           {:ok, %Object{} = event} <- PyJSON.decode(raw) do
        [event]
      else
        _ -> []
      end
    end)
  end

  defp replies_answer(replies, event_id, helper) do
    helper = helper || %Object{}

    PyJSON.object(
      replies: replies,
      for_event_id: event_id,
      profile: Object.get(helper, "profile"),
      model: Object.get(helper, "model"),
      cost_per_use: Object.get(helper, "cost_per_use")
    )
  end

  defp last_chars(text, n) do
    length = String.length(text)
    if length > n, do: String.slice(text, length - n, n), else: text
  end

  @doc """
  `last_exchange`: the agent's latest reply and the user message it
  answers, newest first and at most 400 events back; nil while the user
  spoke last.
  """
  def last_exchange(newest_first) do
    newest_first
    |> Stream.take(@events_read)
    |> Enum.reduce_while(nil, fn event, reply ->
      cond do
        reply == nil and starts_turn?(event) ->
          {:halt, :user_last}

        reply == nil ->
          case agent_text(event) do
            nil -> {:cont, nil}
            text -> {:cont, {event, text}}
          end

        starts_turn?(event) ->
          {:halt, {:done, elem(reply, 0), elem(reply, 1), message_text(event)}}

        true ->
          {:cont, reply}
      end
    end)
    |> case do
      :user_last -> nil
      nil -> nil
      {:done, event, text, request} -> {event, text, request}
      {event, text} -> {event, text, nil}
    end
  end

  # starts_turn: a user message, not a /goal nudge, not an awareness copy.
  defp starts_turn?(event) do
    Object.get(event, "kind") == "MessageEvent" and Object.get(event, "source") == "user" and
      Object.get(event, "sender") != @goal_sender and not awareness_note?(event)
  end

  defp awareness_note?(event) do
    sender = Object.get(event, "sender")

    with true <- is_binary(sender) and String.starts_with?(sender, @conversation_sender_prefix),
         [first | _] <- content(event),
         %Object{} <- first,
         "text" <- Object.get(first, "type"),
         text when is_binary(text) <- Object.get(first, "text") do
      String.starts_with?(text, @awareness_prefixes)
    else
      _ -> false
    end
  end

  defp agent_text(event) do
    cond do
      Object.get(event, "kind") == "MessageEvent" and Object.get(event, "source") == "agent" ->
        message_text(event)

      Object.get(event, "kind") == "ActionEvent" and Object.get(event, "source") == "agent" and
        match?(%Object{}, Object.get(event, "action")) and
          Object.get(Object.get(event, "action"), "kind") == "FinishAction" ->
        case Object.get(Object.get(event, "action"), "message") do
          text when is_binary(text) and text != "" -> text
          _ -> nil
        end

      true ->
        nil
    end
  end

  defp content(event) do
    case Object.get(event, "llm_message") do
      %Object{} = message ->
        case Object.get(message, "content") do
          list when is_list(list) -> list
          _ -> []
        end

      _ ->
        []
    end
  end

  # extract_message_text: the text parts joined by spaces, stripped; nil
  # when empty.
  defp message_text(event) do
    text =
      for %Object{} = part <- content(event), Object.get(part, "type") == "text" do
        to_string(Object.get(part, "text"))
      end
      |> Enum.join(" ")
      |> String.trim()

    if text == "", do: nil, else: text
  end

  @splitlines ~r/\r\n|[\n\r\v\f\x{1c}\x{1d}\x{1e}\x{85}\x{2028}\x{2029}]/u
  @leading ~c"-*•0123456789.) "
  @quotes ~c"\"'“”"

  @doc "`parse_replies`: at most three distinct lines of at most 80 characters."
  def parse_replies(text) do
    text
    |> String.split(@splitlines)
    |> then(fn lines -> if List.last(lines) == "", do: Enum.drop(lines, -1), else: lines end)
    |> Enum.reduce([], fn line, acc ->
      reply =
        line
        |> String.trim()
        |> strip_leading(@leading)
        |> String.trim()
        |> strip_both(@quotes)

      if reply != "" and String.length(reply) <= @reply_max_length and reply not in acc,
        do: acc ++ [reply],
        else: acc
    end)
    |> Enum.take(@replies_kept)
  end

  defp strip_leading(text, chars) do
    case String.next_codepoint(text) do
      {<<c::utf8>>, rest} -> if c in chars, do: strip_leading(rest, chars), else: text
      _ -> text
    end
  end

  defp strip_both(text, chars) do
    text
    |> strip_leading(chars)
    |> String.reverse()
    |> strip_leading(chars)
    |> String.reverse()
  end

  defp py_repr(text) do
    if String.contains?(text, "'") and not String.contains?(text, "\""),
      do: "\"#{text}\"",
      else: "'#{String.replace(text, "'", "\\'")}'"
  end

  defp cipher, do: Cipher.from_config(Config.current())
  defp settings_store, do: Store.new(Store.default_dir(), cipher())
  defp profile_store, do: LLMStore.new(Store.default_dir())
end
