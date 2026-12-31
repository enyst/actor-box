defmodule ActorBox.LLM.ResponsesBridge do
  @moduledoc """
  LiteLLM's Responses bridge: `litellm.completion`/`acompletion` sends a
  chat request for a model whose LiteLLM model info says `mode:
  "responses"` (the Codex and Pro models) to `POST <base_url>/responses`
  instead, and reads the Responses answer back as a chat completion.

  The SDK's `LLM.acompletion` (the resolution judge) reaches such a model
  this way. Only what that call sends is bridged: text messages, no
  tools, no stream. Each message becomes an `input` item
  (`{"type": "message", "role", "content": [{"type": "input_text"}]}`),
  `max_completion_tokens` becomes `max_output_tokens`, `reasoning_effort`
  becomes `reasoning: {"effort"}`, the other Responses parameters pass in
  the chat request's order and the rest (`seed`) is dropped; then the
  Responses parameters of `litellm_extra_body` (the rest dropped), then the
  cache key. The answer's `output_text` parts are the content. A bare model
  name counts as `openai/`, as LiteLLM infers it.

  Recorded against the Python server (test/fixtures/agent_run_http.json):
  "the inbox: a judge on a Responses-only model", "... named without its
  provider", "... with a seed and an extra body", and "a Pro judge".
  """

  @behaviour ActorBox.LLM.Adapter

  alias ActorBox.LLM.{Call, ChatCompletions, Error, Features, Response}
  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  @models ActorBox.Agent.Data.get("responses_bridge")

  @doc "Whether LiteLLM's completion sends this LLM's model to /responses."
  def bridged?(llm) do
    model = Object.get(llm, "model") || ""

    # LiteLLM infers `openai` for a bare OpenAI model name.
    Features.provider(model) in ["openai", nil] and ChatCompletions.wire_model(model) in @models
  end

  @impl true
  def request(%Call{llm: llm} = call) do
    cond do
      call.tools != [] ->
        {:error, not_implemented("tools through LiteLLM's Responses bridge")}

      Object.get(llm, "stream") == true ->
        {:error, not_implemented("a stream through LiteLLM's Responses bridge")}

      true ->
        with {:ok, base} <- ChatCompletions.bridge_base_url(llm),
             {:ok, input} <- input(call.messages) do
          {params, cache} = ChatCompletions.bridge_params(call)

          body =
            PyJSON.object(
              model: ChatCompletions.wire_model(Object.get(llm, "model")),
              input: input
            )
            |> put_params(params)
            |> put_params(extra_body(Object.get(llm, "litellm_extra_body")))
            |> put_params(cache)

          headers =
            Enum.map(ChatCompletions.bridge_headers(llm, call.context), fn
              {"accept", _} -> {"accept", "*/*"}
              header -> header
            end)

          {:ok,
           %{
             method: :post,
             url: String.trim_trailing(base, "/") <> "/responses",
             headers: headers,
             body: PyJSON.encode!(body),
             stream: false
           }}
        end
    end
  end

  # ResponsesAPIOptionalRequestParams: what LiteLLM's bridge keeps (a
  # chat parameter it does not know, such as `seed`, is dropped).
  @supported ~w(include instructions max_output_tokens metadata parallel_tool_calls
                previous_response_id reasoning store background stream temperature text
                tool_choice tools top_p truncation user service_tier safety_identifier
                prompt max_tool_calls prompt_cache_key prompt_cache_retention
                prompt_cache_options stream_options top_logprobs partial_images
                context_management)

  # _map_optional_params_to_responses_api_request, in order: a key set
  # again keeps its place.
  defp put_params(body, pairs) do
    Enum.reduce(pairs, body, fn {key, value}, acc ->
      case param(to_string(key), value) do
        nil -> acc
        {k, v} -> Object.put(acc, k, v)
      end
    end)
  end

  defp param(_key, nil), do: nil

  defp param(key, n) when key in ["max_tokens", "max_completion_tokens"],
    do: {"max_output_tokens", n}

  defp param("reasoning_effort", %Object{} = e), do: {"reasoning", e}
  defp param("reasoning_effort", e), do: {"reasoning", PyJSON.object(effort: e)}
  defp param(key, value) when key in @supported, do: {key, value}
  defp param(_key, _value), do: nil

  # _extract_extra_body_params: the extra body's Responses parameters move
  # up; the rest is dropped.
  defp extra_body(%Object{pairs: pairs}),
    do: Enum.filter(pairs, fn {k, _} -> k in @supported or k == "reasoning_effort" end)

  defp extra_body(_), do: []

  defp input(messages) do
    Enum.reduce_while(messages, {:ok, []}, fn message, {:ok, acc} ->
      case text(message) do
        {:ok, text} ->
          item =
            PyJSON.object(
              type: "message",
              role: message.role,
              content: [PyJSON.object(type: "input_text", text: text)]
            )

          {:cont, {:ok, acc ++ [item]}}

        :error ->
          {:halt,
           {:error, not_implemented("non-text content through LiteLLM's Responses bridge")}}
      end
    end)
  end

  defp text(%{role: role, content: content}) when role in ["system", "user", "assistant"] do
    parts = List.wrap(content)

    if Enum.all?(parts, &match?(%{type: "text"}, &1)),
      do: {:ok, Enum.map_join(parts, "", & &1.text)},
      else: :error
  end

  defp text(_), do: :error

  @impl true
  def parse(_call, body) do
    with {:ok, %Object{} = data} <- PyJSON.decode(to_string(body)),
         output when is_list(output) <- Object.get(data, "output") do
      texts =
        for %Object{} = item <- output,
            Object.get(item, "type") == "message",
            %Object{} = part <- List.wrap(Object.get(item, "content")),
            Object.get(part, "type") == "output_text",
            do: Object.get(part, "text")

      {:ok,
       %Response{
         id: Object.get(data, "id"),
         content: if(texts == [], do: nil, else: Enum.join(texts)),
         tool_calls: [],
         finish_reason: "stop",
         usage: usage(Object.get(data, "usage"))
       }}
    else
      _ ->
        {:error,
         %Error{
           kind: :server,
           status: 500,
           message: "litellm.InternalServerError: invalid Responses answer"
         }}
    end
  end

  @impl true
  def parse_stream(_call, _events),
    do: {:error, not_implemented("a stream through LiteLLM's Responses bridge")}

  defp usage(%Object{} = u) do
    input = Object.get(u, "input_tokens") || 0
    output = Object.get(u, "output_tokens") || 0

    %{
      prompt_tokens: input,
      completion_tokens: output,
      total_tokens: Object.get(u, "total_tokens") || input + output
    }
  end

  defp usage(_), do: nil

  defp not_implemented(what),
    do: %Error{kind: :not_implemented, message: "Not implemented in actor-box yet: " <> what}
end
