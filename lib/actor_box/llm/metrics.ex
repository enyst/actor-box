defmodule ActorBox.LLM.Metrics do
  @moduledoc """
  The SDK's `Telemetry.on_response` on a conversation's `stats` (a
  plaintext `ConversationStats` dump): for the LLM's `usage_id`, the
  response latency, then the cost, then the token usage, as `Metrics`
  records them.

  The cost is the provider's own (`usage.cost`, as OpenRouter and LiteLLM
  proxies report it) when positive, else the LLM's `input_cost_per_token`
  and `output_cost_per_token` when both are set (LiteLLM's
  `custom_cost_per_token`: prompt tokens times the input rate plus
  completion tokens times the output rate); otherwise no cost is recorded.
  LiteLLM's price table for named models is not ported, so a priced model
  without explicit rates records none, but for the credential gate's
  `openai/gpt-4o-mini`, whose rates are recorded with its features.
  """

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  @doc "A new `Metrics` for a model: nothing spent yet."
  def zero(model) do
    PyJSON.object(
      model_name: model,
      accumulated_cost: 0.0,
      max_budget_per_task: nil,
      accumulated_token_usage: zero_usage(model),
      cost_by_currency: %Object{},
      costs: [],
      response_latencies: [],
      token_usages: []
    )
  end

  defp zero_usage(model) do
    PyJSON.object(
      model: model,
      prompt_tokens: 0,
      completion_tokens: 0,
      cache_read_tokens: 0,
      cache_write_tokens: 0,
      reasoning_tokens: 0,
      context_window: 0,
      per_turn_token: 0,
      response_id: ""
    )
  end

  @doc "`stats` after a response."
  def record(%Object{} = stats, %Object{} = llm, response, info) do
    usage_id = Object.get(llm, "usage_id") || "default"
    usage_map = Object.get(stats, "usage_to_metrics") || %Object{}
    model = Object.get(llm, "model")

    metrics = Object.get(usage_map, usage_id) || zero(model)
    # The records' label: the session's current model, given by the caller.
    model = Map.get(info, :label_model) || model

    model_name = Object.get(metrics, "model_name") || model
    response_id = response.id || ""

    # Each record names the session's current model (`:label_model`, by
    # default the calling LLM's); the running total keeps the ledger's name.
    metrics =
      metrics
      |> append(
        "response_latencies",
        PyJSON.object(
          model: model,
          latency: max(info.latency, 0.0),
          response_id: response_id
        )
      )
      |> add_cost(cost(llm, response.usage), model)
      |> add_tokens(
        response.usage,
        response_id,
        info,
        {model, model_name},
        context_window(llm, info)
      )

    Object.put(stats, "usage_to_metrics", Object.put(usage_map, usage_id, metrics))
  end

  defp append(metrics, key, item),
    do: Object.put(metrics, key, (Object.get(metrics, key) || []) ++ [item])

  defp cost(_llm, nil), do: nil

  defp cost(llm, usage) do
    reported = usage[:cost]

    cond do
      is_number(reported) and reported > 0 ->
        reported * 1.0

      is_number(Object.get(llm, "input_cost_per_token")) and
          is_number(Object.get(llm, "output_cost_per_token")) ->
        usage.prompt_tokens * Object.get(llm, "input_cost_per_token") +
          usage.completion_tokens * Object.get(llm, "output_cost_per_token")

      prices = table_prices(llm) ->
        priced(prices, usage)

      true ->
        nil
    end
  end

  # The prices recorded from LiteLLM's table (the credential gate's model
  # only), as LiteLLM's generic_cost_per_token counts them: cached prompt
  # tokens at the cache-read rate, the rest at the input rate.
  defp table_prices(llm) do
    case ActorBox.LLM.Features.for_llm(llm) do
      nil -> nil
      features -> Object.get(features, "prices")
    end
  end

  defp priced(prices, usage) do
    cached = usage.cache_read_tokens || 0

    (usage.prompt_tokens - cached) * Object.get(prices, "input_cost_per_token") +
      cached * Object.get(prices, "cache_read_input_token_cost") +
      usage.completion_tokens * Object.get(prices, "output_cost_per_token")
  end

  defp add_cost(metrics, nil, _model), do: metrics

  defp add_cost(metrics, value, model) do
    by_currency = Object.get(metrics, "cost_by_currency") || %Object{}
    total = (Object.get(by_currency, "USD") || 0.0) + value

    by_currency =
      if total > 0,
        do: Object.put(by_currency, "USD", total),
        else: Object.delete(by_currency, "USD")

    metrics
    |> Object.put("cost_by_currency", by_currency)
    |> Object.put("accumulated_cost", (Object.get(metrics, "accumulated_cost") || 0.0) + value)
    |> append(
      "costs",
      PyJSON.object(
        model: model,
        cost: value,
        timestamp: System.os_time(:microsecond) / 1_000_000
      )
    )
  end

  defp add_tokens(metrics, nil, _id, _info, _model, _window), do: metrics

  defp add_tokens(metrics, usage, response_id, info, {model, model_name}, window) do
    counts = [
      prompt_tokens: usage.prompt_tokens,
      completion_tokens: usage.completion_tokens,
      cache_read_tokens: usage.cache_read_tokens,
      cache_write_tokens: usage.cache_write_tokens,
      reasoning_tokens: usage.reasoning_tokens
    ]

    if Enum.all?(counts, fn {_, n} -> n == 0 end) do
      metrics
    else
      per_turn = usage.prompt_tokens + usage.completion_tokens

      entry =
        PyJSON.object(
          [model: model] ++
            counts ++
            [
              context_window: window,
              per_turn_token: per_turn,
              response_id: response_id,
              attempt_id: info.attempt_id
            ]
        )

      accumulated =
        case Object.get(metrics, "accumulated_token_usage") do
          %Object{} = acc ->
            sum = fn key -> Object.get(acc, key) + Keyword.fetch!(counts, String.to_atom(key)) end

            PyJSON.object(
              model: Object.get(acc, "model"),
              prompt_tokens: sum.("prompt_tokens"),
              completion_tokens: sum.("completion_tokens"),
              cache_read_tokens: sum.("cache_read_tokens"),
              cache_write_tokens: sum.("cache_write_tokens"),
              reasoning_tokens: sum.("reasoning_tokens"),
              context_window: max(Object.get(acc, "context_window"), window),
              per_turn_token: per_turn,
              response_id: Object.get(acc, "response_id")
            )

          _ ->
            PyJSON.object(
              [model: model_name] ++
                counts ++ [context_window: window, per_turn_token: per_turn, response_id: ""]
            )
        end

      metrics
      |> append("token_usages", entry)
      |> Object.put("accumulated_token_usage", accumulated)
    end
  end

  defp context_window(llm, info) do
    Object.get(llm, "max_input_tokens") || info[:max_input_tokens] || 0
  end
end
