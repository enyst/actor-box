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
  becomes `reasoning: {"effort"}`; the rest passes as it is, in the chat
  request's order. The answer's `output_text` parts are the content.

  Recorded against the Python server: "the inbox: a judge on a
  Responses-only model" (test/fixtures/agent_run_http.json).
  """

  @behaviour ActorBox.LLM.Adapter

  alias ActorBox.LLM.{Call, ChatCompletions, Error, Features, Response}
  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  @models ActorBox.Agent.Data.get("responses_bridge")

  @doc "Whether LiteLLM's completion sends this LLM's model to /responses."
  def bridged?(llm) do
    model = Object.get(llm, "model") || ""

    Features.provider(model) == "openai" and ChatCompletions.wire_model(model) in @models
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
          body =
            PyJSON.object(
              [model: ChatCompletions.wire_model(Object.get(llm, "model")), input: input] ++
                Enum.map(ChatCompletions.bridge_params(call), &param/1)
            )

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

  defp param({"max_completion_tokens", n}), do: {"max_output_tokens", n}
  defp param({"reasoning_effort", e}), do: {"reasoning", PyJSON.object(effort: e)}
  defp param(pair), do: pair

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
