defmodule ActorBox.LLM.Client do
  @moduledoc """
  `LLM.agenerate`, on the adapters of `ActorBox.LLM.Adapter`: pick the
  protocol for the model, send the request, retry as the SDK's
  `RetryMixin` does, and time the answer for the metrics.

  The adapter: Responses for a model whose features say
  `uses_responses_api`, Anthropic Messages for `anthropic/` models, Chat
  Completions otherwise. A model whose features are unknown (not recorded,
  and no OpenAI-compatible endpoint) is not called.

  Retries: rate limits, server errors, timeouts and dropped connections are
  retried `num_retries` times, waiting `retry_multiplier * 2^n` seconds
  bounded by `retry_min_wait` and `retry_max_wait` (tenacity's
  `wait_exponential`); the per-attempt timeout is the LLM's `timeout`.
  """

  require Logger

  alias ActorBox.LLM.{AnthropicMessages, Call, ChatCompletions, Error, Features, HTTP, Responses}
  alias ActorBox.PyJSON.Object

  @doc "The adapter module for an LLM's call."
  def adapter(%Call{llm: llm, features: features}) do
    cond do
      Features.get(features, "uses_responses_api") == true -> Responses
      Features.provider(Object.get(llm, "model") || "") == "anthropic" -> AnthropicMessages
      true -> ChatCompletions
    end
  end

  @doc """
  Call the model: `{:ok, response, %{latency: seconds, attempt_id: hex}}` or
  `{:error, %Error{}}`.
  """
  def generate(%Call{llm: llm} = call) do
    case Features.for_llm(llm) do
      nil ->
        {:error,
         %Error{
           kind: :not_implemented,
           message:
             "Not implemented in actor-box yet: the model #{Object.get(llm, "model")} (no recorded features)"
         }}

      features ->
        call = %{call | features: features}
        adapter = adapter(call)

        with {:ok, req} <- adapter.request(call) do
          attempt(adapter, call, req, 0)
        end
    end
  end

  defp attempt(adapter, call, req, n) do
    attempt_id = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    started = System.monotonic_time(:microsecond)

    result =
      case HTTP.request(req, timeout_ms(call.llm)) do
        {:ok, status, _headers, {:events, events}} when status in 200..299 ->
          adapter.parse_stream(call, events)

        {:ok, status, _headers, body} when status in 200..299 ->
          adapter.parse(call, body)

        {:ok, status, _headers, body} ->
          {:error, status_error(status, body)}

        {:error, :timeout} ->
          {:error, %Error{kind: :timeout, message: "Request timed out"}}

        {:error, reason} ->
          {:error, %Error{kind: :connection, message: "Connection error: #{inspect(reason)}"}}
      end

    latency = (System.monotonic_time(:microsecond) - started) / 1_000_000

    case result do
      {:ok, response} ->
        {:ok, response, %{latency: latency, attempt_id: attempt_id}}

      {:error, error} ->
        retries = Object.get(call.llm, "num_retries") || 0

        if Error.retryable?(error) and n < retries do
          wait = wait_seconds(call.llm, n)
          Logger.warning("LLM call failed (#{error.message}); retrying in #{wait}s")
          Process.sleep(round(wait * 1000))
          attempt(adapter, call, req, n + 1)
        else
          {:error, error}
        end
    end
  end

  defp status_error(status, body) do
    kind =
      cond do
        status in [401, 403] -> :auth
        status == 429 -> :rate_limit
        status >= 500 -> :server
        true -> :bad_request
      end

    %Error{
      kind: kind,
      status: status,
      message: "HTTP #{status}: #{String.slice(to_string(body), 0, 2000)}"
    }
  end

  defp timeout_ms(llm) do
    case Object.get(llm, "timeout") do
      n when is_number(n) and n > 0 -> round(n * 1000)
      _ -> 300_000
    end
  end

  # tenacity wait_exponential(multiplier, min, max) before retry n + 1.
  defp wait_seconds(llm, n) do
    multiplier = Object.get(llm, "retry_multiplier") || 8
    min = Object.get(llm, "retry_min_wait") || 8
    max = Object.get(llm, "retry_max_wait") || 64
    (multiplier * :math.pow(2, n)) |> max(min) |> min(max)
  end
end
