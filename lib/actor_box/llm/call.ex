defmodule ActorBox.LLM.Call do
  @moduledoc """
  A provider-neutral LLM call, what `LLM.agenerate` receives:

  - `llm`: the LLM's settings, its plaintext dump (an `Object`);
  - `features`: `ActorBox.LLM.Features` for its model;
  - `messages`: `[%{role:, content: [part], ...}]`, each part
    `%{type: "text", text:, cache_prompt:}`;
  - `tools`: the declared tools (`ActorBox.Agent.Tools.Tool`);
  - `sync`: made as `LLM.completion` makes it (the title) rather than
    on the agent's async path (LiteLLM words some errors differently);
  - `completion`: made as `LLM.completion`/`acompletion` makes it, through
    LiteLLM's chat completions, never the Responses API (the resolution
    judge);
  - `context`: the call context (`session_id` and `prompt_cache_key`, the
    conversation id, as `LLMCallContext.for_conversation` makes them).
  """

  defstruct [
    :llm,
    :features,
    :gate,
    :on_event,
    messages: [],
    tools: [],
    context: %{},
    sync: false,
    completion: false
  ]

  @type t :: %__MODULE__{}
end

defmodule ActorBox.LLM.Response do
  @moduledoc """
  A model's answer: `id`, the assistant `content` (text or nil), the
  `reasoning_content` (text or nil, as LiteLLM normalizes it), the
  `thinking_blocks` (Anthropic-style blocks, as the SDK's `ThinkingBlock`
  and `RedactedThinkingBlock` keep them: `Object`s, a thinking block's
  `signature` nil when absent), the
  `tool_calls` (raw, as the provider sent them), the `usage`
  (`%{prompt_tokens:, completion_tokens:, cache_read_tokens:,
  cache_write_tokens:, reasoning_tokens:, cost:}`, or nil) and the
  `finish_reason`. `choices` is false for an answer without a choice (the
  rest then empty but `id` and `usage`): it is metered, then fails as
  `LLMNoResponseError`.
  """

  defstruct [
    :id,
    :content,
    :reasoning_content,
    :finish_reason,
    :usage,
    tool_calls: [],
    thinking_blocks: [],
    choices: true
  ]

  @type t :: %__MODULE__{}
end

defmodule ActorBox.LLM.Error do
  @moduledoc """
  A failed call: `kind` (`:not_implemented`, `:bad_request`, `:auth`,
  `:rate_limit`, `:server`, `:bad_gateway`, `:timeout`, `:connection`,
  `:malformed`, `:no_response`, `:not_found`, `:api_error`,
  `:content_policy`, `:context_window`, `:malformed_history`), the
  HTTP `status` if any, a `message`, and `quota` (the provider says an
  allowance is exhausted: never retried). `code/1` names it as the SDK's
  exception classes do (`ConversationErrorEvent.code`). `answered` lists,
  in order, the `{response, info}` of the call's attempts the model did
  answer (an empty answer is still metered, as the SDK's telemetry does).
  """

  defexception [:kind, :status, :message, quota: false, answered: []]

  @doc """
  Whether the SDK's retry policy retries it (`transient_error_condition`):
  its retried classes, or an HTTP status that is transient (408, 409, 429,
  5xx), unless the error is quota exhaustion (`quota`).
  """
  def retryable?(%__MODULE__{kind: kind, status: status, quota: quota}) do
    transient =
      kind in [:rate_limit, :server, :bad_gateway, :timeout, :connection, :no_response] or
        status in [408, 409, 429] or (is_integer(status) and status in 500..599)

    transient and not quota
  end

  @doc "The SDK exception class name for the error."
  def code(%__MODULE__{kind: kind}) do
    case kind do
      :not_implemented -> "NotImplementedError"
      :bad_request -> "LLMBadRequestError"
      :content_policy -> "LLMContentPolicyViolationError"
      :context_window -> "LLMContextWindowExceedError"
      :malformed_history -> "LLMMalformedConversationHistoryError"
      :auth -> "LLMAuthenticationError"
      :rate_limit -> "LLMRateLimitError"
      :server -> "LLMServiceUnavailableError"
      :timeout -> "LLMTimeoutError"
      :connection -> "LLMServiceUnavailableError"
      :malformed -> "LLMResponseError"
      :no_response -> "LLMNoResponseError"
      # Not mapped by the SDK: LiteLLM's own class.
      :bad_gateway -> "BadGatewayError"
      :not_found -> "NotFoundError"
      :api_error -> "APIError"
      # egress.GateError: terminal, never retried.
      :gate -> "GateError"
    end
  end
end
