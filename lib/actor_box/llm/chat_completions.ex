defmodule ActorBox.LLM.ChatCompletions do
  @moduledoc """
  OpenAI-compatible Chat Completions (`POST <base_url>/chat/completions`),
  as the SDK sends it through LiteLLM's OpenAI provider and the OpenAI
  client:

  - the body is compact JSON, non-ASCII kept: `model` (the provider prefix
    taken off), `messages`, the sampling parameters the model takes
    (`temperature`, `top_p`; `top_k` is dropped, as LiteLLM drops it for
    OpenAI with `drop_params`), `max_completion_tokens`
    (`effective_max_output_tokens`), `reasoning_effort` where the model
    supports it, `tools`, `prompt_cache_key` (the conversation id) where
    supported, `prompt_cache_retention`, then `stream` and
    `stream_options: {include_usage: true}` for a streaming LLM, and the
    LLM's `litellm_extra_body`;
  - the headers: `Authorization: Bearer <api_key>` when a key is set, the
    OpenRouter attribution headers (`HTTP-Referer`, `X-Title`) from the
    LLM's `openrouter_site_url` and `openrouter_app_name`, the LLM's
    `extra_headers`, and `x-litellm-session-id` (the conversation id);
  - a message is `{"content": [{"type": "text", "text": ...}], "role": ...}`
    (`Message.to_chat_dict` with the list serializer).

  Recorded and replayed against the Python server for `openai/` models on
  a custom `base_url` (test/fixtures/agent_run_http.json). The parameters
  of reasoning models and prompt caching (`cache_control` markers) follow
  `select_chat_options` but are not recorded yet.
  """

  @behaviour ActorBox.LLM.Adapter

  alias ActorBox.LLM.{Call, Error, Features, Response}
  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  @default_base %{
    "openai" => "https://api.openai.com/v1"
  }

  @impl true
  def request(%Call{llm: llm, features: features} = call) do
    model = Object.get(llm, "model")

    with {:ok, base} <- base_url(llm),
         :ok <- string_serializer(features) do
      stream = Object.get(llm, "stream") == true

      body =
        PyJSON.object(
          [model: wire_model(model), messages: Enum.map(call.messages, &message/1)] ++
            params(llm, features) ++
            tools(call.tools) ++
            cache_params(call, llm, features) ++
            if(stream,
              do: [stream: true, stream_options: PyJSON.object(include_usage: true)],
              else: []
            )
        )

      body = extra_body(body, Object.get(llm, "litellm_extra_body"))

      {:ok,
       %{
         method: :post,
         url: String.trim_trailing(base, "/") <> "/chat/completions",
         headers: headers(llm, call.context),
         body: PyJSON.encode!(body),
         stream: stream
       }}
    end
  end

  defp base_url(llm) do
    case Object.get(llm, "base_url") do
      url when is_binary(url) and url != "" ->
        {:ok, url}

      _ ->
        case Map.fetch(@default_base, Features.provider(Object.get(llm, "model")) || "openai") do
          {:ok, url} ->
            {:ok, url}

          :error ->
            {:error,
             %Error{
               kind: :not_implemented,
               message:
                 "Not implemented in actor-box yet: the default endpoint of #{Object.get(llm, "model")} (set a base_url)"
             }}
        end
    end
  end

  defp string_serializer(features) do
    if Features.get(features, "force_string_serializer") == true,
      do:
        {:error,
         %Error{
           kind: :not_implemented,
           message: "Not implemented in actor-box yet: string message content"
         }},
      else: :ok
  end

  @doc "The model name LiteLLM sends: the provider prefix taken off."
  def wire_model(model) do
    case String.split(model, "/", parts: 2) do
      [_provider, name] -> name
      [name] -> name
    end
  end

  # select_chat_options, then LiteLLM's OpenAI parameter mapping.
  defp params(llm, features) do
    reasoning = Features.get(features, "supports_reasoning_effort") == true
    sampling = Features.get(features, "supports_sampling_params")
    thinking = Features.get(features, "thinking_mode")
    model = String.downcase(Object.get(llm, "model") || "")

    keep_sampling =
      not (sampling == false or
             (sampling == nil and reasoning and not String.contains?(model, "gemini"))) and
        thinking != "manual"

    sampling_params =
      if keep_sampling,
        do: for(k <- ~w(temperature top_p), (v = Object.get(llm, k)) != nil, do: {k, v}),
        else: []

    max_tokens =
      case Object.get(llm, "max_output_tokens") || Features.get(features, "max_output_tokens") do
        nil -> []
        n -> [{max_tokens_key(llm), n}]
      end

    effort =
      case {reasoning, Object.get(llm, "reasoning_effort")} do
        {true, effort} when effort != nil -> [{"reasoning_effort", effort}]
        _ -> []
      end

    seed =
      case Object.get(llm, "seed") do
        nil -> []
        seed -> [{"seed", seed}]
      end

    sampling_params ++ max_tokens ++ seed ++ effort
  end

  defp max_tokens_key(llm) do
    if String.starts_with?(Object.get(llm, "model") || "", "azure"),
      do: "max_tokens",
      else: "max_completion_tokens"
  end

  defp tools([]), do: []

  defp tools(tools), do: [{"tools", Enum.map(tools, & &1.openai)}]

  defp cache_params(call, llm, features) do
    key =
      if Features.get(features, "supports_prompt_cache_key") == true and
           call.context[:prompt_cache_key],
         do: [{"prompt_cache_key", call.context[:prompt_cache_key]}],
         else: []

    retention =
      case Object.get(llm, "prompt_cache_retention") do
        value when is_binary(value) ->
          if Features.get(features, "supports_prompt_cache_retention") == true,
            do: [{"prompt_cache_retention", value}],
            else: []

        _ ->
          []
      end

    key ++ retention
  end

  defp extra_body(body, %Object{pairs: pairs}) when pairs != [] do
    Enum.reduce(pairs, body, fn {k, v}, acc -> Object.put(acc, k, v) end)
  end

  defp extra_body(body, _), do: body

  defp headers(llm, context) do
    key =
      case Object.get(llm, "api_key") do
        key when is_binary(key) and key != "" -> [{"authorization", "Bearer " <> key}]
        _ -> []
      end

    openrouter =
      [
        {"HTTP-Referer", Object.get(llm, "openrouter_site_url")},
        {"X-Title", Object.get(llm, "openrouter_app_name")}
      ]
      |> Enum.filter(fn {_, v} -> is_binary(v) and v != "" end)

    extra =
      case Object.get(llm, "extra_headers") do
        %Object{pairs: pairs} -> Enum.map(pairs, fn {k, v} -> {k, to_string(v)} end)
        _ -> []
      end

    session =
      if context[:session_id], do: [{"x-litellm-session-id", context[:session_id]}], else: []

    [{"content-type", "application/json"}, {"accept", "application/json"}] ++
      key ++ merge_headers(openrouter, extra ++ session)
  end

  # Later headers win over earlier ones of the same name (case-insensitive).
  defp merge_headers(base, over) do
    names = MapSet.new(over, fn {k, _} -> String.downcase(k) end)
    Enum.reject(base, fn {k, _} -> MapSet.member?(names, String.downcase(k)) end) ++ over
  end

  @doc "`Message.to_chat_dict()` (list serializer) of a neutral message."
  def message(%{role: role, content: parts}) do
    content =
      Enum.map(parts, fn part ->
        pairs = [type: "text", text: part.text]

        pairs =
          if part[:cache_prompt],
            do: pairs ++ [cache_control: PyJSON.object(type: "ephemeral")],
            else: pairs

        PyJSON.object(pairs)
      end)

    PyJSON.object(content: content, role: role)
  end

  ## Answers

  @impl true
  def parse(_call, body) do
    with {:ok, %Object{} = data} <- PyJSON.decode(body),
         [%Object{} = choice | _] <- Object.get(data, "choices") do
      message = Object.get(choice, "message") || %Object{}

      {:ok,
       %Response{
         id: Object.get(data, "id"),
         content: Object.get(message, "content"),
         tool_calls: Object.get(message, "tool_calls") || [],
         finish_reason: Object.get(choice, "finish_reason"),
         usage: usage(Object.get(data, "usage"))
       }}
    else
      _ ->
        {:error, %Error{kind: :malformed, message: "The model's answer is not a chat completion"}}
    end
  end

  @impl true
  def parse_stream(_call, events) do
    decoded =
      Enum.flat_map(events, fn text ->
        case PyJSON.decode(text) do
          {:ok, %Object{} = chunk} -> [chunk]
          _ -> []
        end
      end)

    id = Enum.find_value(decoded, &Object.get(&1, "id"))

    {content, finish, tool_calls} =
      Enum.reduce(decoded, {nil, nil, []}, fn chunk, {text, finish, calls} ->
        case Object.get(chunk, "choices") do
          [%Object{} = choice | _] ->
            delta = Object.get(choice, "delta") || %Object{}

            text =
              case Object.get(delta, "content") do
                piece when is_binary(piece) -> (text || "") <> piece
                _ -> text
              end

            calls = calls ++ (Object.get(delta, "tool_calls") || [])
            {text, Object.get(choice, "finish_reason") || finish, calls}

          _ ->
            {text, finish, calls}
        end
      end)

    usage =
      decoded
      |> Enum.map(&Object.get(&1, "usage"))
      |> Enum.reject(&is_nil/1)
      |> List.last()

    if decoded == [] do
      {:error, %Error{kind: :malformed, message: "The model's stream carried no chunks"}}
    else
      {:ok,
       %Response{
         id: id,
         content: content,
         tool_calls: tool_calls,
         finish_reason: finish,
         usage: usage(usage)
       }}
    end
  end

  defp usage(%Object{} = usage) do
    prompt_details = Object.get(usage, "prompt_tokens_details")
    completion_details = Object.get(usage, "completion_tokens_details")

    %{
      prompt_tokens: Object.get(usage, "prompt_tokens") || 0,
      completion_tokens: Object.get(usage, "completion_tokens") || 0,
      cache_read_tokens: detail(prompt_details, "cached_tokens"),
      cache_write_tokens: Object.get(usage, "cache_creation_input_tokens") || 0,
      reasoning_tokens: detail(completion_details, "reasoning_tokens"),
      cost: Object.get(usage, "cost")
    }
  end

  defp usage(_), do: nil

  defp detail(%Object{} = details, key), do: Object.get(details, key) || 0
  defp detail(_, _), do: 0
end
