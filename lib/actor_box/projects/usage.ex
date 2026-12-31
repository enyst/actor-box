defmodule ActorBox.Projects.Usage do
  @moduledoc """
  `project_usage.sum_project_usage`: a project's LLM usage, each member's
  `usage_to_metrics` (from its saved state, as the conversation list reads
  it) summed with `Metrics.merge`, which keeps each currency apart.
  """

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  @token_fields ~w(prompt_tokens completion_tokens cache_read_tokens cache_write_tokens reasoning_tokens)

  # A _Tally: a fresh Metrics() (its token usage TokenUsage(model="default"))
  # plus whether every ledger was priced.
  defp tally(model_name \\ nil),
    do: %{model_name: model_name, cost: 0.0, by_currency: [], tokens: tokens0(), priced: true}

  defp tokens0 do
    %{
      "model" => "default",
      "prompt_tokens" => 0,
      "completion_tokens" => 0,
      "cache_read_tokens" => 0,
      "cache_write_tokens" => 0,
      "reasoning_tokens" => 0,
      "context_window" => 0,
      "per_turn_token" => 0,
      "response_id" => ""
    }
  end

  # Metrics.merge, then _unpriced.
  defp add(t, %Object{} = metrics) do
    by_currency =
      Enum.reduce(currencies(metrics), t.by_currency, fn {currency, amount}, acc ->
        total = (List.keyfind(acc, currency, 0, {currency, 0.0}) |> elem(1)) + amount

        if total > 0,
          do: List.keystore(acc, currency, 0, {currency, total}),
          else: List.keydelete(acc, currency, 0)
      end)

    tokens =
      case Object.get(metrics, "accumulated_token_usage") do
        %Object{} = other ->
          Map.merge(
            t.tokens,
            Map.new(@token_fields, &{&1, t.tokens[&1] + (Object.get(other, &1) || 0)})
          )
          |> Map.put(
            "context_window",
            max(t.tokens["context_window"], Object.get(other, "context_window") || 0)
          )
          |> Map.put("per_turn_token", Object.get(other, "per_turn_token") || 0)

        _ ->
          t.tokens
      end

    %{
      t
      | cost: t.cost + (Object.get(metrics, "accumulated_cost") || 0.0),
        by_currency: by_currency,
        tokens: tokens,
        priced: t.priced and not unpriced?(metrics)
    }
  end

  # MetricsSnapshot._saved_before_currencies: an old ledger's cost is USD.
  defp currencies(metrics) do
    case Object.get(metrics, "cost_by_currency") do
      %Object{pairs: pairs} ->
        pairs

      _ ->
        cost = Object.get(metrics, "accumulated_cost") || 0
        if cost > 0, do: [{"USD", cost}], else: []
    end
  end

  defp unpriced?(metrics) do
    case Object.get(metrics, "accumulated_token_usage") do
      %Object{} = t ->
        (Object.get(metrics, "accumulated_cost") || 0) == 0 and
          (Object.get(t, "prompt_tokens") || 0) + (Object.get(t, "completion_tokens") || 0) > 0

      _ ->
        false
    end
  end

  defp amount(t), do: Enum.reduce(t.by_currency, 0, fn {_, v}, acc -> acc + v end)

  defp used?(t),
    do: amount(t) > 0 or t.tokens["prompt_tokens"] + t.tokens["completion_tokens"] > 0

  defp currency(%{by_currency: []}), do: "USD"
  defp currency(%{by_currency: [{c, _}]}), do: c
  defp currency(_), do: nil

  defp spend(t) do
    currency = currency(t)

    PyJSON.object(
      model_name: t.model_name,
      cost: if(currency != nil, do: amount(t) / 1, else: nil),
      currency: currency,
      cost_by_currency: %Object{pairs: Enum.sort(t.by_currency)},
      priced: t.priced,
      accumulated_token_usage:
        PyJSON.object(
          for k <-
                ~w(model prompt_tokens completion_tokens cache_read_tokens cache_write_tokens reasoning_tokens context_window per_turn_token response_id),
              do: {k, t.tokens[k]}
        )
    )
  end

  @doc """
  Sum `members` (`{id_hex, title, usage_to_metrics | nil}`, nil when the
  state can't be read) for project `project_hex`.
  """
  def sum(project_hex, coordinator_hex, members) do
    {total, by_model, rows} =
      Enum.reduce(members, {tally(), [], []}, fn {id, title, usage}, {total, by_model, rows} ->
        {own, total, by_model} =
          case usage do
            %Object{pairs: pairs} ->
              Enum.reduce(pairs, {tally(), total, by_model}, fn {_usage_id, metrics},
                                                                {own, total, by_model} ->
                name = Object.get(metrics, "model_name")
                model = List.keyfind(by_model, name, 0, {name, tally(name)}) |> elem(1)

                {add(own, metrics), add(total, metrics),
                 List.keystore(by_model, name, 0, {name, add(model, metrics)})}
              end)

            _ ->
              {nil, total, by_model}
          end

        row =
          PyJSON.object(
            conversation_id: id,
            title: title,
            coordinator: id == coordinator_hex,
            usage: if(own, do: spend(own))
          )

        {total, by_model, rows ++ [{row, if(own, do: amount(own), else: 0.0)}]}
      end)

    models =
      by_model
      |> Enum.map(&elem(&1, 1))
      |> Enum.filter(&used?/1)
      |> Enum.sort_by(&amount/1, :desc)

    total = if length(models) == 1, do: %{total | model_name: hd(models).model_name}, else: total

    rows =
      Enum.sort_by(rows, fn {row, amount} -> {not Object.get(row, "coordinator"), -amount} end)

    PyJSON.object(
      project_id: project_hex,
      total: spend(total),
      complete: Enum.all?(rows, fn {row, _} -> Object.get(row, "usage") != nil end),
      models: Enum.map(models, &spend/1),
      conversations: Enum.map(rows, &elem(&1, 0))
    )
  end
end
