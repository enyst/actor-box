defmodule ActorBox.LLM.Client do
  @moduledoc """
  `LLM.agenerate`, on the adapters of `ActorBox.LLM.Adapter`: pick the
  protocol for the model, send the request, retry as the SDK's
  `RetryMixin` does, and time the answer for the metrics.

  The adapter: Responses for a model whose features say
  `uses_responses_api`, Anthropic Messages for `anthropic/` models, Chat
  Completions otherwise. A model whose features are unknown (not recorded,
  and no OpenAI-compatible endpoint) is not called.

  Retries: rate limits, server errors, timeouts, dropped connections and
  answers that are no response (`LLMNoResponseError`: no choice, or no
  text, tool calls, reasoning or thinking blocks) are retried; `num_retries` is the number
  of attempts in all (tenacity's `stop_after_attempt`: 1 is a single
  attempt, as is 0). Between attempts the wait is
  `retry_multiplier * 2^(n - 1)` seconds after attempt n, bounded by
  `retry_min_wait` and `retry_max_wait` (tenacity's `wait_exponential`);
  after a no-response answer at temperature 0 the next attempts go at
  temperature 1.0. The per-attempt timeout is the LLM's `timeout`. Every
  answered attempt is handed to the `:on_answer` callback as it is
  answered, before any retry wait (`Telemetry.on_response` and its stats
  callback fire inside the retry boundary), and returned for metering,
  whatever the outcome.
  """

  require Logger

  alias ActorBox.LLM.{
    AnthropicMessages,
    Call,
    ChatCompletions,
    Error,
    Features,
    HTTP,
    Response,
    Responses,
    ResponsesBridge
  }

  alias ActorBox.PyJSON.Object
  alias ActorBox.Secrets.Egress

  @doc "The adapter module for an LLM's call."
  def adapter(%Call{llm: llm, features: features} = call) do
    cond do
      call.completion and ResponsesBridge.bridged?(llm) -> ResponsesBridge
      Features.get(features, "uses_responses_api") == true and not call.completion -> Responses
      Features.provider(Object.get(llm, "model") || "") == "anthropic" -> AnthropicMessages
      true -> ChatCompletions
    end
  end

  @doc """
  Call the model: `{:ok, response, info, metered}` or `{:error, %Error{}}`.
  `info` is `%{latency: seconds, attempt_id: hex}`; `metered` lists the
  `{response, info}` of every attempt the model answered, in order, the
  last one included (an error's `answered` lists them likewise): each is
  metered as `Telemetry.on_response` does, even one that was retried.

  Options: `on_answer: fun(response, info)`, called for each answered
  attempt when it is answered, before the checks that make it no response
  and before a retry's wait (so an interrupt during the wait finds it
  recorded).
  """
  def generate(%Call{llm: llm} = call, opts \\ []) do
    on_answer = Keyword.get(opts, :on_answer, fn _response, _info -> :ok end)
    call = %{call | on_event: Keyword.get(opts, :on_event)}

    # LLM._gate_chat_key, checked before anything else: an LLM on the
    # credential gate calls it over its Unix socket, or fails with a
    # GateError (no retry, no other route).
    case Egress.chat_key(llm) do
      {:error, {:gate, message}} -> {:error, %Error{kind: :gate, message: message}}
      gate -> generate(%{call | gate: gate}, llm, on_answer)
    end
  end

  defp generate(call, llm, on_answer) do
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
          attempt(adapter, call, req, 1, [], on_answer)
        end
    end
  end

  # Attempt `n` (from 1). tenacity's stop_after_attempt(num_retries): the
  # call makes at most `num_retries` attempts in all (one when it is 0).
  defp attempt(adapter, call, req, n, answered, on_answer) do
    attempt_id = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    started = System.monotonic_time(:microsecond)

    result =
      case transport(call, req) do
        {:ok, status, _headers, {:events, events}} when status in 200..299 ->
          adapter.parse_stream(call, events)

        {:ok, status, _headers, body} when status in 200..299 ->
          adapter.parse(call, body)

        {:ok, status, _headers, body} ->
          {:error, status_error(status, body, call.llm)}

        {:gate, message} ->
          {:error, %Error{kind: :gate, message: message}}

        {:error, :timeout} ->
          {:error, %Error{kind: :timeout, message: "Request timed out"}}

        {:error, reason} ->
          {:error, %Error{kind: :connection, message: "Connection error: #{inspect(reason)}"}}
      end

    latency = (System.monotonic_time(:microsecond) - started) / 1_000_000
    info = %{latency: latency, attempt_id: attempt_id}

    # LLM._post_process_chat_response: telemetry first (every answer is
    # metered), then the checks that make an answer no response.
    result =
      case result do
        {:ok, response} ->
          answered = answered ++ [{response, info}]
          on_answer.(response, info)

          case no_response(response) do
            nil -> {:ok, response, info, answered}
            message -> {:error, %Error{kind: :no_response, message: message, answered: answered}}
          end

        {:error, error} ->
          {:error, %{error | answered: answered}}
      end

    with {:error, error} <- result do
      attempts = Object.get(call.llm, "num_retries") || 0

      if Error.retryable?(error) and n < attempts do
        wait = wait_seconds(call.llm, n)
        Logger.warning("LLM call failed (#{error.message}); retrying in #{wait}s")
        Process.sleep(round(wait * 1000))
        {call, req} = before_retry(adapter, call, req, error)
        attempt(adapter, call, req, n + 1, error.answered, on_answer)
      else
        result
      end
    end
  end

  # RetryMixin's before_sleep: after an LLMNoResponseError at temperature
  # 0, the next attempts go at temperature 1.0 (an unset temperature stays
  # unset; any other stays).
  defp before_retry(adapter, call, req, %Error{kind: :no_response}) do
    temperature = Object.get(call.llm, "temperature")

    if is_number(temperature) and temperature == 0 do
      Logger.warning(
        "LLMNoResponseError with temperature=0, setting temperature to 1.0 for next attempt."
      )

      call = %{call | llm: Object.put(call.llm, "temperature", 1.0)}

      case adapter.request(call) do
        {:ok, req} -> {call, req}
        {:error, _} -> {call, req}
      end
    else
      {call, req}
    end
  end

  defp before_retry(_adapter, call, req, _error), do: {call, req}

  # The message of the LLMNoResponseError an answer is, or nil: no choice
  # at all, or a choice with no text, no tool calls, no reasoning and no
  # thinking blocks (unless it was cut off by the output-token cap).
  defp no_response(%Response{choices: false} = response),
    do: "Response choices is less than 1. Response: " <> repr(response)

  defp no_response(response) do
    text = response.content

    if response.finish_reason == "length" or (is_binary(text) and String.trim(text) != "") or
         response.tool_calls != [] or response.reasoning_content not in [nil, ""] or
         response.thinking_blocks != [] do
      nil
    else
      "Response choices[0] message has no content, tool calls, or reasoning. Response: " <>
        repr(response)
    end
  end

  # A short Python-style repr of the answer, in the shape of LiteLLM's
  # ModelResponse repr (which the SDK puts in the detail).
  defp repr(response) do
    r = &ActorBox.Settings.Validators.py_repr/1
    usage = response.usage || %{}

    choices =
      if response.choices,
        do:
          "[Choices(finish_reason=#{r.(response.finish_reason)}, " <>
            "index=0, message=Message(content=#{r.(response.content)}, role='assistant', tool_calls=None))]",
        else: "[]"

    "ModelResponse(id=#{r.(response.id)}, choices=#{choices}, " <>
      "usage=Usage(completion_tokens=#{r.(usage[:completion_tokens])}, prompt_tokens=#{r.(usage[:prompt_tokens])}))"
  end

  # LiteLLM's exception_type for an OpenAI-compatible endpoint, then the
  # SDK's map_provider_exception: the class by status code (only LiteLLM's
  # status branch is ported, not the checks on the error's text before it),
  # and the text `str()` of it reads: "litellm.InternalServerError:
  # InternalServerError: OpenAIException - <message>", the message the
  # endpoint's error object carries (`{"error": {"message": ...}}`). Without
  # one the text is "HTTP <status>: <body>". A 400 or 422 whose text reads
  # as an authentication failure (looks_like_auth_error) is one; a 4xx or
  # 502 whose text names a content filter is a content-policy block; a 403 or
  # another status LiteLLM has no class for stays its APIError and a 404
  # its NotFoundError, whatever the text; a 502 stays a BadGatewayError.
  # Retries are Error.retryable?/1's; an exhausted quota
  # (is_quota_exhaustion_error) is never retried.
  defp status_error(status, body, llm) do
    {class, prefix, kind} = litellm_class(status)
    text = error_message(body)
    # _map_openai_exception: a rate limit's text first, then a context
    # window's (whatever the status) makes LiteLLM's
    # ContextWindowExceededError, a BadRequestError (400).
    error_str = "Error code: #{status} - #{body}"

    # (The rate-limit text is read whether or not the body has a message.)
    rate_limit = rate_limit_text?(error_str, status)
    litellm_window = text != nil and not rate_limit and litellm_context_window?(error_str)

    {class, prefix, status, kind} =
      cond do
        # LiteLLM's RateLimitError (429) whatever the status: retried, and
        # never read as a context window.
        rate_limit -> {"RateLimitError", "RateLimitError: ", 429, :rate_limit}
        litellm_window -> {class, prefix, 400, :bad_request}
        true -> {class, prefix, status, kind}
      end

    message =
      cond do
        text == nil ->
          "HTTP #{status}: #{String.slice(to_string(body), 0, 2000)}"

        litellm_window ->
          "litellm.ContextWindowExceededError: litellm.BadRequestError: " <>
            "ContextWindowExceededError: #{exception_provider(llm)} - #{text}"

        true ->
          "litellm.#{class}: #{prefix}#{exception_provider(llm)} - #{text}"
      end

    kind =
      cond do
        # map_provider_exception: a context window exceeded first (LiteLLM's
        # ContextWindowExceededError or the SDK's own patterns), then a
        # malformed history; both send the agent to its condenser.
        kind in [:bad_request, :api_error, :server] and context_window?(message, body) ->
          :context_window

        kind in [:bad_request, :api_error, :server] and malformed_history?(message) ->
          :malformed_history

        kind == :bad_request and auth_text?(message) ->
          :auth

        # is_content_policy_violation: LiteLLM classes the SDK maps no
        # earlier (not rate limits, timeouts, 500 or 503).
        kind in [:bad_request, :api_error, :not_found, :bad_gateway] and
            content_policy_text?(message) ->
          :content_policy

        true ->
          kind
      end

    %Error{kind: kind, status: status, message: message, quota: quota?(status, message, body)}
  end

  # LiteLLM's ContextWindowExceededError (exception_mapping_utils) and the
  # SDK's LONG_PROMPT_PATTERNS.
  @context_window_patterns [
    "this model's maximum context length is",
    "longer than the model's maximum context length",
    "requested token count exceeds the model's maximum context length",
    "contextwindowexceedederror",
    "prompt is too long",
    "input length and `max_tokens` exceed context limit",
    "please reduce the length of",
    "exceeds the available context size",
    "context length exceeded",
    "input exceeds the context window",
    "context window exceeds limit"
  ]

  defp context_window?(message, body) do
    text = String.downcase(message)

    Enum.any?(@context_window_patterns, &String.contains?(text, &1)) or
      Regex.match?(
        ~r/\\?["']code\\?["']\s*:\s*\\?["']context_length_exceeded\\?["']/,
        to_string(body)
      )
  end

  # ExceptionCheckers.is_error_str_context_window_exceeded.
  @litellm_context_window [
    "exceed context limit",
    "this model's maximum context length is",
    "string too long. expected a string with maximum length",
    "model's maximum context limit",
    "is longer than the model's context length",
    "input tokens exceed the configured limit",
    "`inputs` tokens + `max_new_tokens` must be",
    "exceeds the available context size",
    "exceeds the maximum number of tokens allowed"
  ]

  defp litellm_context_window?(error_str) do
    text = String.downcase(error_str)

    cond do
      String.contains?(text, "string_above_max_length") ->
        false

      String.contains?(text, "invalid 'user'") and String.contains?(text, "string too long") ->
        false

      Enum.any?(@litellm_context_window, &String.contains?(text, &1)) ->
        true

      String.contains?(text, "current length is") and String.contains?(text, "while limit is") ->
        true

      String.contains?(text, "maximum input length is") and String.contains?(text, "tokens") ->
        true

      String.contains?(text, "input too long:") and
          String.contains?(text, "input tokens, limit is") ->
        true

      true ->
        false
    end
  end

  # ExceptionCheckers.is_error_str_rate_limit.
  defp rate_limit_text?(error_str, status) do
    text = String.downcase(error_str)

    (Regex.match?(~r/\b429\b/, error_str) and status == 429) or
      Regex.match?(~r/rate[\s_\-]*limit/, text) or
      String.contains?(text, "service tier capacity exceeded")
  end

  # MALFORMED_HISTORY_PATTERNS.
  @malformed_history_patterns [
    "tool_use ids were found without `tool_result` blocks immediately after",
    "`tool_use` ids were found without `tool_result` blocks immediately after",
    "each `tool_use` block must have a corresponding `tool_result` block in the next message",
    "each tool_use must have a single result",
    "found multiple `tool_result` blocks with id:",
    "unexpected `tool_use_id` found in `tool_result` blocks",
    "each `tool_result` block must have a corresponding `tool_use` block in the previous message",
    "must be followed by tool messages responding to each 'tool_call_id'",
    "messages with role 'tool' must be a response to a preceding message with 'tool_calls'",
    "failed to parse tool call arguments as json"
  ]

  defp malformed_history?(message) do
    text = String.downcase(message)
    Enum.any?(@malformed_history_patterns, &String.contains?(text, &1))
  end

  @content_policy_patterns [
    "content_policy",
    "content filtering policy",
    "output blocked by content filtering"
  ]

  defp content_policy_text?(message) do
    text = String.downcase(message)
    Enum.any?(@content_policy_patterns, &String.contains?(text, &1))
  end

  @quota_patterns ["usage_limit_reached", "insufficient_quota"]

  # is_quota_exhaustion_error: the patterns in the text, or a rate limit
  # whose error code or type names them (or a spent budget).
  defp quota?(status, message, body) do
    text = String.downcase(message)

    Enum.any?(@quota_patterns, &String.contains?(text, &1)) or
      (status == 429 and
         (String.contains?(text, "budget_exceeded") or
            String.contains?(text, "budget has been exceeded") or
            error_codes(body) |> Enum.any?(&(&1 in ["budget_exceeded" | @quota_patterns]))))
  end

  defp error_codes(body) do
    with {:ok, %Object{} = data} <- ActorBox.PyJSON.decode(to_string(body)),
         %Object{} = error <- Object.get(data, "error") do
      [Object.get(error, "code"), Object.get(error, "type")]
    else
      _ -> []
    end
  end

  @auth_patterns [
    "invalid api key",
    "unauthorized",
    "missing api key",
    "invalid authentication",
    "access denied",
    "status 401",
    "status 403"
  ]

  defp auth_text?(message) do
    text = String.downcase(message)
    Enum.any?(@auth_patterns, &String.contains?(text, &1))
  end

  defp error_message(body) do
    with {:ok, %Object{} = data} <- ActorBox.PyJSON.decode(to_string(body)) do
      error = Object.get(data, "error")
      inner = if match?(%Object{}, error), do: error, else: data

      case Object.get(inner, "message") do
        text when is_binary(text) and text != "" -> text
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  defp litellm_class(status) do
    case status do
      s when s in [400, 422] -> {"BadRequestError", "", :bad_request}
      401 -> {"AuthenticationError", "AuthenticationError: ", :auth}
      404 -> {"NotFoundError", "NotFoundError: ", :not_found}
      408 -> {"Timeout", "Timeout Error: ", :timeout}
      429 -> {"RateLimitError", "RateLimitError: ", :rate_limit}
      500 -> {"InternalServerError", "InternalServerError: ", :server}
      502 -> {"BadGatewayError", "BadGatewayError: ", :bad_gateway}
      503 -> {"ServiceUnavailableError", "ServiceUnavailableError: ", :server}
      504 -> {"Timeout", "Timeout Error: ", :timeout}
      _ -> {"APIError", "APIError: ", :api_error}
    end
  end

  @doc false
  def exception_provider(llm) do
    case Features.provider(Object.get(llm, "model") || "") || "openai" do
      "openai" -> "OpenAIException"
      <<first::utf8, rest::binary>> -> String.upcase(<<first::utf8>>) <> rest <> "Exception"
    end
  end

  defp transport(%Call{gate: {:ok, reference}, llm: llm}, req) do
    {:ok, body} = ActorBox.PyJSON.decode(IO.iodata_to_binary(req.body))

    timeout =
      case Object.get(llm, "timeout") do
        n when is_number(n) and n > 0 -> round(n * 1000)
        _ -> 90_000
      end

    case Egress.chat(reference, body, timeout) do
      {:ok, answer} -> {:ok, 200, [], answer}
      {:error, {:gate, message}} -> {:gate, message}
    end
  end

  defp transport(call, req), do: HTTP.request(req, timeout_ms(call.llm), call.on_event)

  defp timeout_ms(llm) do
    case Object.get(llm, "timeout") do
      n when is_number(n) and n > 0 -> round(n * 1000)
      _ -> 300_000
    end
  end

  # tenacity wait_exponential(multiplier, min, max) after attempt n.
  defp wait_seconds(llm, n) do
    multiplier = Object.get(llm, "retry_multiplier") || 8
    min = Object.get(llm, "retry_min_wait") || 8
    max = Object.get(llm, "retry_max_wait") || 64
    (multiplier * :math.pow(2, n - 1)) |> max(min) |> min(max)
  end
end
