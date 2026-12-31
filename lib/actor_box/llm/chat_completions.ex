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
  alias ActorBox.Settings.Validators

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
          [model: wire_model(model), messages: Enum.map(call.messages, &message(&1, features))] ++
            params(llm, features) ++
            tools(call.tools) ++
            allowed_params(llm, features) ++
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

  @doc false
  # The chat request's parameters after `messages` and `tools` (sampling,
  # max tokens, reasoning effort, cache key), for LiteLLM's Responses
  # bridge, which maps them onto a Responses request.
  def bridge_params(%Call{llm: llm, features: features} = call) do
    params(llm, features) ++ allowed_params(llm, features) ++ cache_params(call, llm, features)
  end

  @doc false
  def bridge_base_url(llm), do: base_url(llm)

  @doc false
  def bridge_headers(llm, context), do: headers(llm, context)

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
      case {reasoning and not explicit_reasoning?(llm), Object.get(llm, "reasoning_effort")} do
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

  # A reasoning effort the caller declared supported (capability_overrides)
  # goes in `allowed_openai_params`: LiteLLM passes it through after the
  # parameters it maps itself.
  defp allowed_params(llm, features) do
    effort = Object.get(llm, "reasoning_effort")

    if explicit_reasoning?(llm) and Features.get(features, "supports_reasoning_effort") == true and
         effort != nil,
       do: [{"reasoning_effort", effort}],
       else: []
  end

  defp explicit_reasoning?(llm) do
    case Object.get(llm, "capability_overrides") do
      %Object{} = overrides -> is_boolean(Object.get(overrides, "supports_reasoning_effort"))
      _ -> false
    end
  end

  defp cache_params(call, llm, features) do
    key =
      if Features.get(features, "supports_prompt_cache_key") == true and
           call.context[:prompt_cache_key],
         do: [{"prompt_cache_key", call.context[:prompt_cache_key]}],
         else: []

    # LLM.acompletion's chat request for a Responses model (the
    # resolution judge's) goes without it: LiteLLM drops it there.
    retention =
      if call.completion and Features.get(features, "uses_responses_api") == true,
        do: [],
        else: retention(llm, features)

    key ++ retention
  end

  defp retention(llm, features) do
    case Object.get(llm, "prompt_cache_retention") do
      value when is_binary(value) ->
        if Features.get(features, "supports_prompt_cache_retention") == true,
          do: [{"prompt_cache_retention", value}],
          else: []

      _ ->
        []
    end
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

  @doc """
  `Message.to_chat_dict()` (list serializer) of a neutral message: blank
  text parts are dropped (a dropped part's cache marker moves to the part
  before it), no part left is `content: ""`, an assistant message's
  `thinking_blocks` follow the role, and its `reasoning_content` is sent
  where the model's features say `send_reasoning_content`.
  """
  def message(%{role: role, content: parts} = message, features \\ nil) do
    content =
      parts
      |> Enum.reject(&(&1[:type] == "image"))
      |> Enum.reduce([], fn part, acc ->
        if String.trim(part.text || "") == "" do
          if role != "tool" and part[:cache_prompt] and acc != [] do
            [last | rest] = acc
            [Object.put(last, "cache_control", PyJSON.object(type: "ephemeral")) | rest]
          else
            acc
          end
        else
          text = if role == "tool", do: truncate_tool_text(part.text), else: part.text
          pairs = [type: "text", text: text]

          pairs =
            if part[:cache_prompt],
              do: pairs ++ [cache_control: PyJSON.object(type: "ephemeral")],
              else: pairs

          [PyJSON.object(pairs) | acc]
        end
      end)
      |> Enum.reverse()

    tool_calls =
      case {role, message[:tool_calls]} do
        {"assistant", [_ | _] = calls} -> calls
        _ -> nil
      end

    # A tool-call turn with no text sends no content at all.
    content =
      cond do
        tool_calls != nil and content == [] -> :none
        content == [] -> ""
        true -> content
      end

    reasoning =
      case message[:reasoning_content] do
        text when is_binary(text) and text != "" ->
          if features && Features.get(features, "send_reasoning_content") == true,
            do: [reasoning_content: text],
            else: []

        _ ->
          []
      end

    # _list_serializer: an assistant message's thinking blocks, each as
    # ThinkingBlock.model_dump() (a missing signature is null).
    thinking =
      case {role, message[:thinking_blocks]} do
        {"assistant", [_ | _] = blocks} -> [thinking_blocks: Enum.map(blocks, &thinking_dump/1)]
        _ -> []
      end

    calls =
      if tool_calls,
        do: [
          tool_calls:
            Enum.map(tool_calls, fn call ->
              PyJSON.object(
                id: Object.get(call, "id"),
                type: "function",
                function:
                  PyJSON.object(
                    name: Object.get(call, "name"),
                    arguments: Object.get(call, "arguments")
                  )
              )
            end)
        ],
        else: []

    threading =
      if role == "tool" and message[:tool_call_id] != nil,
        do: [tool_call_id: message.tool_call_id, name: message[:name]],
        else: []

    content = if content == :none, do: [], else: [content: content]

    PyJSON.object(content ++ [role: role] ++ thinking ++ calls ++ threading ++ reasoning)
  end

  @tool_text_limit 50_000
  @truncate_notice "<response clipped><NOTE>Due to the max output limit, only part of the full response has been shown to you.</NOTE>"

  # Message._maybe_truncate_tool_text.
  defp truncate_tool_text(text),
    do: ActorBox.Tools.FileEditor.truncate(text, @tool_text_limit, @truncate_notice)

  defp thinking_dump(%Object{} = block) do
    case Object.get(block, "type") do
      "thinking" ->
        PyJSON.object(
          type: "thinking",
          thinking: Object.get(block, "thinking"),
          signature: Object.get(block, "signature")
        )

      _ ->
        PyJSON.object(type: "redacted_thinking", data: Object.get(block, "data"))
    end
  end

  ## Answers

  @impl true
  def parse(call, body) do
    with {:ok, data} <- answer_object(call, body) do
      case Object.get(data, "choices") do
        [%Object{} = choice | _] ->
          message = Object.get(choice, "message")

          with {:ok, blocks} <- thinking_blocks(Object.get(message, "thinking_blocks")) do
            {:ok,
             %Response{
               id: Object.get(data, "id"),
               content: Object.get(message, "content"),
               reasoning_content: Object.get(message, "reasoning_content"),
               thinking_blocks: blocks,
               tool_calls: Object.get(message, "tool_calls") || [],
               finish_reason: Object.get(choice, "finish_reason"),
               usage: usage(Object.get(data, "usage"))
             }}
          end

        [] ->
          # No choice: metered, then no response (Gemini does this).
          {:ok,
           %Response{
             id: Object.get(data, "id"),
             choices: false,
             usage: usage(Object.get(data, "usage"))
           }}
      end
    end
  end

  # What the OpenAI client and LiteLLM accept as a completion: JSON (a
  # leading BOM is fine), an object, with a list of choices that each have
  # a message with a role. Anything else LiteLLM raises as an
  # InternalServerError (status 500), which the SDK retries. Its text
  # differs between LLM.completion (sync: the title) and the agent's async
  # path for a body that does not decode.
  defp answer_object(call, body) do
    with {:ok, text} <- text(to_string(body)),
         {:ok, value} <- json(text) do
      case value do
        %Object{} = data ->
          case {Object.has_key?(data, "choices"), Object.get(data, "choices")} do
            {false, _} ->
              invalid(
                call,
                "litellm.APIError: LiteLLM: provider returned a response with no " <>
                  "'choices'. Raw keys: #{raw_keys(data)}"
              )

            {true, choices} when not is_list(choices) ->
              invalid(
                call,
                "litellm.APIError: LiteLLM: provider returned 'choices' that is not " <>
                  "a list (#{Validators.py_type(choices)}). Raw keys: #{raw_keys(data)}"
              )

            {true, choices} ->
              if Enum.all?(choices, &choice?/1),
                do: {:ok, data},
                else: invalid(call, "Invalid response object")
          end

        other ->
          invalid(
            call,
            "Empty or invalid response from LLM endpoint. Received: " <>
              "#{Validators.py_repr(other)}. Check the reverse proxy or model server configuration."
          )
      end
    else
      {:undecodable, reason} -> invalid(call, undecodable(call, reason))
    end
  end

  defp choice?(%Object{} = choice) do
    case Object.get(choice, "message") do
      %Object{} = message -> Object.has_key?(message, "role")
      _ -> false
    end
  end

  defp choice?(_), do: false

  defp raw_keys(data), do: Validators.py_repr(Object.keys(data))

  # json.loads on bytes: json.detect_encoding picks UTF-8 (a BOM dropped),
  # UTF-16 or UTF-32 from a BOM or the pattern of zero bytes.
  defp text(<<0xEF, 0xBB, 0xBF, rest::binary>>), do: utf8(rest)
  defp text(<<0xFF, 0xFE, 0, 0, rest::binary>>), do: other(rest, {:utf32, :little})
  defp text(<<0, 0, 0xFE, 0xFF, rest::binary>>), do: other(rest, {:utf32, :big})
  defp text(<<0xFF, 0xFE, rest::binary>>), do: other(rest, {:utf16, :little})
  defp text(<<0xFE, 0xFF, rest::binary>>), do: other(rest, {:utf16, :big})
  defp text(<<0, 0, _, _, _::binary>> = b), do: other(b, {:utf32, :big})
  defp text(<<0, _, _, _, _::binary>> = b), do: other(b, {:utf16, :big})
  defp text(<<_, 0, 0, 0, _::binary>> = b), do: other(b, {:utf32, :little})
  defp text(<<_, 0, _, _, _::binary>> = b), do: other(b, {:utf16, :little})
  defp text(<<0, _>> = b), do: other(b, {:utf16, :big})
  defp text(<<_, 0>> = b), do: other(b, {:utf16, :little})
  defp text(b), do: utf8(b)

  # Not matched: Python's codec message for a bad UTF-16 or UTF-32 body.
  defp other(body, encoding) do
    case :unicode.characters_to_binary(body, encoding, :utf8) do
      text when is_binary(text) -> {:ok, text}
      _ -> {:undecodable, "#{codec_name(encoding)} codec can't decode the response"}
    end
  end

  defp codec_name({:utf16, :little}), do: "'utf-16-le'"
  defp codec_name({:utf16, :big}), do: "'utf-16-be'"
  defp codec_name({:utf32, :little}), do: "'utf-32-le'"
  defp codec_name({:utf32, :big}), do: "'utf-32-be'"

  defp utf8(body) do
    case :unicode.characters_to_binary(body, :utf8, :utf8) do
      text when is_binary(text) ->
        {:ok, text}

      {:incomplete, good, _} ->
        {:undecodable, codec_error(good, body, "unexpected end of data")}

      {:error, good, <<byte, _::binary>>} ->
        reason =
          if byte in 0x80..0xBF or byte in [0xC0, 0xC1] or byte >= 0xF5,
            do: "invalid start byte",
            else: "invalid continuation byte"

        {:undecodable, codec_error(good, body, reason)}
    end
  end

  defp codec_error(good, body, reason) do
    pos = byte_size(good)
    byte = :binary.at(body, pos)
    hex = byte |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(2, "0")
    "'utf-8' codec can't decode byte 0x#{hex} in position #{pos}: #{reason}"
  end

  defp json(text) do
    case ActorBox.PyErrors.json_loads(text) do
      {:ok, value} -> {:ok, value}
      {:error, reason} -> {:undecodable, reason}
    end
  end

  defp undecodable(%Call{sync: true}, reason) do
    "error - #{reason}, Received response - <APIResponse [200 OK] " <>
      "type=<class 'openai.types.chat.chat_completion.ChatCompletion'>>, Type of response - " <>
      "<class 'openai._legacy_response.LegacyAPIResponse'>"
  end

  defp undecodable(_call, reason), do: reason

  defp invalid(call, text) do
    {:error,
     %Error{
       kind: :server,
       status: 500,
       message:
         "litellm.InternalServerError: InternalServerError: " <>
           "#{ActorBox.LLM.Client.exception_provider(call.llm)} - #{text}"
     }}
  end

  # Message.from_llm_chat_message: a block of type "thinking" is a
  # ThinkingBlock (`thinking`, `signature` or nil), any other a
  # RedactedThinkingBlock (`data`); other keys are dropped. LiteLLM's
  # OpenAI provider passes `message.thinking_blocks` through as sent.
  defp thinking_blocks(nil), do: {:ok, []}

  defp thinking_blocks(blocks) when is_list(blocks) do
    blocks
    |> Enum.reduce_while([], fn block, acc ->
      case thinking_block(block) do
        {:ok, block} -> {:cont, [block | acc]}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      :error ->
        {:error,
         %Error{kind: :malformed, message: "The model's answer has an invalid thinking block"}}

      list ->
        {:ok, Enum.reverse(list)}
    end
  end

  defp thinking_blocks(_), do: thinking_blocks([:invalid])

  defp thinking_block(%Object{} = block) do
    case {Object.get(block, "type"), Object.get(block, "thinking"), Object.get(block, "data")} do
      {"thinking", thinking, _} when is_binary(thinking) ->
        case Object.get(block, "signature") do
          signature when is_binary(signature) or is_nil(signature) ->
            {:ok, PyJSON.object(type: "thinking", thinking: thinking, signature: signature)}

          _ ->
            :error
        end

      {"redacted_thinking", _, data} when is_binary(data) ->
        {:ok, PyJSON.object(type: "redacted_thinking", data: data)}

      _ ->
        :error
    end
  end

  defp thinking_block(_), do: :error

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

    {content, reasoning, finish, tool_calls} =
      Enum.reduce(decoded, {nil, nil, nil, []}, fn chunk, {text, reasoning, finish, calls} ->
        case Object.get(chunk, "choices") do
          [%Object{} = choice | _] ->
            delta = Object.get(choice, "delta") || %Object{}
            text = append_piece(text, Object.get(delta, "content"))
            reasoning = append_piece(reasoning, Object.get(delta, "reasoning_content"))
            calls = calls ++ (Object.get(delta, "tool_calls") || [])
            {text, reasoning, Object.get(choice, "finish_reason") || finish, calls}

          _ ->
            {text, reasoning, finish, calls}
        end
      end)

    tool_calls = merge_tool_call_deltas(tool_calls)

    usage =
      decoded
      |> Enum.map(&Object.get(&1, "usage"))
      |> Enum.reject(&is_nil/1)
      |> List.last()

    # stream_chunk_builder: the content starts as "" and stays so when no
    # content delta came, unless tool calls did (then None). Thinking
    # blocks in deltas never reach it: LiteLLM's OpenAI stream drops them.
    content =
      cond do
        content != nil -> content
        tool_calls != [] -> nil
        true -> ""
      end

    if decoded == [] do
      {:error, %Error{kind: :malformed, message: "The model's stream carried no chunks"}}
    else
      {:ok,
       %Response{
         id: id,
         content: content,
         reasoning_content: reasoning,
         tool_calls: tool_calls,
         finish_reason: finish,
         usage: usage(usage)
       }}
    end
  end

  # stream_chunk_builder's tool calls (get_combined_tool_content): deltas
  # without a function are skipped; per index the last nonempty id, type and
  # name win and the argument pieces are joined, "{}" when none came; an
  # index that never got both an id and a name is dropped.
  defp merge_tool_call_deltas(deltas) do
    deltas
    |> Enum.filter(&(match?(%Object{}, &1) and match?(%Object{}, Object.get(&1, "function"))))
    |> Enum.group_by(&(Object.get(&1, "index") || 0))
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn {_index, pieces} ->
      functions = Enum.map(pieces, &Object.get(&1, "function"))
      id = last_nonempty(pieces, "id")
      name = last_nonempty(functions, "name")

      arguments =
        case Enum.map_join(functions, &string_piece(Object.get(&1, "arguments"))) do
          "" -> "{}"
          joined -> joined
        end

      if id && name do
        [
          PyJSON.object(
            id: id,
            type: last_nonempty(pieces, "type") || "function",
            function: PyJSON.object(name: name, arguments: arguments)
          )
        ]
      else
        []
      end
    end)
  end

  defp last_nonempty(objects, key) do
    objects
    |> Enum.map(&Object.get(&1, key))
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> List.last()
  end

  defp string_piece(piece) when is_binary(piece), do: piece
  defp string_piece(_), do: ""

  defp append_piece(acc, piece) when is_binary(piece), do: (acc || "") <> piece
  defp append_piece(acc, _), do: acc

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
