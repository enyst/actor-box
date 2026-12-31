defmodule ActorBox.LLM.Adapter do
  @moduledoc """
  One wire protocol to a model: the SDK's `LLM` reaches models through
  LiteLLM; actor-box speaks the few protocols that cover them directly.

  An adapter turns a `ActorBox.LLM.Call` (the provider-neutral request: the
  LLM's settings, its features, the messages, the tools, the call context)
  into an HTTP request, and the answer into an `ActorBox.LLM.Response`.
  `ActorBox.LLM.Client` chooses the adapter, sends the request (with the
  SDK's retries) and keeps the metrics.

  - `ActorBox.LLM.ChatCompletions`: OpenAI-compatible Chat Completions,
    JSON or server-sent events. Implemented.
  - `ActorBox.LLM.Responses`: OpenAI Responses, for models whose features
    say `supports_responses_api` (the SDK's `api_mode: auto`). Not yet.
  - `ActorBox.LLM.ResponsesBridge`: LiteLLM's chat-to-Responses bridge,
    for a chat completion (`call.completion`) to a model LiteLLM only
    reaches through `/responses`. Text messages, no tools, no stream.
  - `ActorBox.LLM.AnthropicMessages`: Anthropic Messages, for `anthropic/`
    models (prompt caching, extended thinking). Not yet.

  An adapter that is not implemented answers `{:error, %ActorBox.LLM.Error{}}`
  from `request/1`, and the run records it as the conversation's error.
  """

  alias ActorBox.LLM.{Call, Error, Response}

  @typedoc "An HTTP request: method, URL, headers (`[{name, value}]`), body."
  @type http_request :: %{
          method: :post,
          url: String.t(),
          headers: [{String.t(), String.t()}],
          body: iodata(),
          stream: boolean()
        }

  @doc "The HTTP request for a call."
  @callback request(Call.t()) :: {:ok, http_request()} | {:error, Error.t()}

  @doc "The response from a complete JSON body (status 2xx)."
  @callback parse(Call.t(), body :: binary()) :: {:ok, Response.t()} | {:error, Error.t()}

  @doc "The response from the events of a stream (each `data:` payload, decoded)."
  @callback parse_stream(Call.t(), events :: [term()]) ::
              {:ok, Response.t()} | {:error, Error.t()}
end
