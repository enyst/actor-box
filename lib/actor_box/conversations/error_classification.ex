defmodule ActorBox.Conversations.ErrorClassification do
  @moduledoc """
  The SDK's `classify_error(code, detail)`
  (`openhands/sdk/event/error_classification.py`): a failure's code and
  detail mapped to `{kind, retryable, user_action}`. Codes whose name is
  authoritative are checked first, then the detail text (casefolded), then
  generic wrapper codes. A saved `ConversationErrorEvent` without a
  classification gets one on read, as the SDK's validator gives it.
  """

  @auth_codes ~w(LLMAuthenticationError ACPAuthRequired)
  @config_codes ~w(LLMBadRequestError ACPInitError ACPSpawnError ACPPromptError NotFoundError LibTmuxException)
  @recoverable_codes ~w(LLMContextWindowExceedError LLMMalformedConversationHistoryError)
  @outcome_codes ~w(MaxIterationsReached ConversationOwnershipLostError)
  @internal_codes ~w(KeyError AssertionError PydanticSerializationError AttributeError TypeError)
  @transient_codes ~w(LLMServiceUnavailableError LLMTimeoutError ReadTimeout LLMNoResponseError
                      MCPTimeoutError BadGatewayError HTTPStatusError RequestError CloudflareError
                      OpenAIError APIError BaseLLMException AnthropicError OpenRouterException
                      OllamaError)

  @auth_tokens [
    "invalid api key",
    "incorrect api key",
    "authentication required",
    "invalid bearer token",
    "invalid proxy server token",
    "unauthorized",
    "error code: 401",
    ~s(status": 401),
    "token_not_found",
    "api key is missing"
  ]
  @quota_tokens [
    "weekly usage limit",
    "daily quota",
    "session usage limit",
    "insufficient balance",
    "more credits",
    "budget has been exceeded"
  ]
  @config_tokens [
    "provider not provided",
    "no models loaded",
    "does not support thinking",
    "model is no longer available",
    "model not found",
    "invalid params",
    "inactive_service",
    "powershell is not available",
    "llm hard timeout",
    "did not return a complete response within the llm timeout"
  ]
  @transient_tokens [
    "timeout",
    "connection error",
    "connection closed",
    "service temporarily unavailable",
    "bad gateway",
    "cloudflare",
    "cannot connect",
    "name or service not known",
    "error code: 5"
  ]
  @internal_tokens [
    "on_token callback",
    "duplicate tool names",
    "list_tools",
    "on_tools_changed",
    "surrogates not allowed"
  ]

  @doc "`{kind, retryable, user_action}` for a failure's code and detail."
  def classify(code, detail \\ "") do
    cond do
      code in @auth_codes -> {"auth", false, "settings"}
      code == "LLMRateLimitError" -> {"rate_limit", true, "retry"}
      code == "MaxBudgetReached" -> {"quota", false, "settings"}
      code in @config_codes -> {"config", false, "settings"}
      code in @recoverable_codes -> {"agent_action", true, "retry"}
      code in @outcome_codes -> {"agent_action", false, "none"}
      code in @internal_codes -> {"internal", false, "none"}
      true -> by_detail(code, :string.casefold(detail || ""))
    end
  end

  defp by_detail(code, text) do
    cond do
      any?(text, @auth_tokens) ->
        {"auth", false, "settings"}

      any?(text, @quota_tokens) ->
        {"quota", false, "settings"}

      any?(text, ["rate limit", "error code: 429", ~s(status": 429)]) ->
        {"rate_limit", true, "retry"}

      any?(text, @config_tokens) ->
        {"config", false, "settings"}

      any?(text, @transient_tokens) ->
        {"transient", true, "retry"}

      any?(text, @internal_tokens) ->
        {"internal", false, "none"}

      code in @transient_codes ->
        {"transient", true, "retry"}

      true ->
        {"unknown", false, "none"}
    end
  end

  defp any?(text, tokens), do: Enum.any?(tokens, &String.contains?(text, &1))
end
