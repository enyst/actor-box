defmodule ActorBox.Agent.ToolCalls do
  @moduledoc """
  The tool calls of a reply, as the SDK's `Agent` handles them.

  `events/3` is `_get_action_event` for each call: the arguments parsed
  (raw control characters escaped on a second try), normalized
  (`_normalize_arguments`, `normalize_tool_call`: aliases, a malformed
  name's leading identifier, the narrow terminal fallback, `file_editor`
  command inference), repaired (`fix_malformed_tool_arguments`), the
  `security_risk` and `summary` taken out, and the action validated. A
  call that fails is an `ActionEvent` without an action followed by an
  `AgentErrorEvent` (`_emit_tool_error`).

  `execute/3` runs one action (`_execute_action_event` under the
  `ParallelToolExecutor`'s error handling): `finish`, `think`,
  `task_tracker`, `file_editor` and `terminal` (`ActorBox.Tools.Terminal`)
  are ported, and every observation has the conversation's secret values
  masked in its strings (`ToolDefinition.__call__`'s
  `mask_secrets_in_model`); a tool with no executor here (the browser, or
  the terminal where tmux is not installed) fails as a Python tool whose
  executor is missing does, with an internal `AgentErrorEvent`, and the
  run goes on. `unmatched/1` is `ConversationState.get_unmatched_actions`.
  """

  require Logger

  alias ActorBox.Conversations.EventLog
  alias ActorBox.PyErrors
  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.{Model, Validators}
  alias ActorBox.Tools.{FileEditor, TaskTracker, Terminal}

  @ported ~w(finish think task_tracker file_editor invoke_skill ask_user react unreact)

  @aliases %{
    "bash" => "terminal",
    "command" => "terminal",
    "execute" => "terminal",
    "execute_bash" => "terminal",
    "git" => "terminal",
    "reset" => "terminal",
    "str_replace" => "file_editor",
    "str_replace_editor" => "file_editor"
  }
  @prefix_aliases ~w(git reset)
  @shell_fallback ~w(find git ls pwd)
  @risk_typos ~w(security_rort securtiy_risk security_riks)
  @editor_hints ~w(old_str new_str insert_line file_text path view_range)

  @agent_outcome PyJSON.object(kind: "agent_action", retryable: true, user_action: "retry")
  @internal PyJSON.object(kind: "internal", retryable: false, user_action: "none")

  @project_tools ActorBox.Tools.Project.tools()
  @mention_tools ActorBox.Tools.ConversationMentions.tools()

  @doc """
  Whether actor-box runs `tool` (a resolved tool's name) or fails it as a
  tool without an executor: `:ported`, `:unavailable` (the browser, and
  the terminal without tmux or with `:terminal_executor` off) or
  `:not_ported`.
  """
  def support(name) do
    cond do
      name in @ported or name in @project_tools or name in @mention_tools -> :ported
      name == "terminal" and terminal?() -> :ported
      name == "terminal" or String.starts_with?(name, "browser_") -> :unavailable
      true -> :not_ported
    end
  end

  # Python's default local setup runs the terminal in tmux; without tmux it
  # would use its subprocess backend, which is not ported.
  defp terminal? do
    Application.get_env(:actor_box, :terminal_executor, true) and
      ActorBox.Tools.Terminal.Tmux.available?()
  end

  @doc """
  The events for a reply's tool calls, in order: each call's `ActionEvent`,
  and after a refused one its `AgentErrorEvent`. `{:not_ported, name}`
  when a call would run a tool actor-box has no answer for.
  """
  def events(response, info, tools, opts \\ []) do
    by_name = Map.new(tools, &{&1.name, &1})
    available = Enum.map(tools, & &1.name)

    calls =
      response.tool_calls
      |> Enum.filter(&(Object.get(&1, "type", "function") == "function"))
      |> Enum.map(fn call ->
        function = Object.get(call, "function") || %Object{}

        PyJSON.object(
          id: Object.get(call, "id"),
          attempt_id: info.attempt_id,
          name: Object.get(function, "name"),
          arguments: Object.get(function, "arguments") || "",
          origin: "completion"
        )
      end)

    shared = %{
      analyzer: Keyword.get(opts, :analyzer, false),
      thought:
        if(is_binary(response.content),
          do: [PyJSON.object(cache_prompt: false, type: "text", text: response.content)],
          else: []
        ),
      reasoning_content: response.reasoning_content,
      thinking_blocks: Enum.map(response.thinking_blocks, &drop_nil/1),
      response_id: response.id
    }

    results =
      calls
      |> Enum.with_index()
      |> Enum.map(fn {call, i} ->
        first =
          if i == 0,
            do: shared,
            else: %{shared | thought: [], reasoning_content: nil, thinking_blocks: []}

        convert(call, by_name, available, first)
      end)

    case Enum.find(results, &match?({:not_ported, _}, &1)) do
      nil -> {:ok, List.flatten(results)}
      found -> found
    end
  end

  defp convert(call, by_name, available, shared) do
    requested = Object.get(call, "name")

    case parse(Object.get(call, "arguments")) do
      {:error, message} ->
        error = "Error validating tool '#{requested}': #{message}. Arguments: unparseable JSON"

        malformed =
          Object.put(
            call,
            "arguments",
            PyJSON.encode_spaced!(
              PyJSON.object(_openhands_malformed_tool_call: true, error: error)
            )
          )

        refused(malformed, requested, error, nil, shared)

      {:ok, parsed} ->
        case normalize(requested, parsed, available) do
          {:error, message, display} ->
            error =
              "Error validating tool '#{display}': #{message}. Parameters provided: #{keys(parsed)}"

            refused(call, display, error, nil, shared)

          {:ok, name, arguments} ->
            case Map.fetch(by_name, name) do
              :error ->
                error = "Tool '#{name}' not found. Available: #{Validators.py_repr(available)}"
                refused(call, name, error, nil, shared)

              {:ok, tool} ->
                cond do
                  client?(tool) -> build_client(call, requested, tool, arguments, shared)
                  tool.mcp != nil -> build_mcp(call, requested, tool, arguments, shared)
                  support(name) == :not_ported -> {:not_ported, name}
                  true -> build(call, requested, tool, arguments, shared)
                end
            end
        end
    end
  end

  defp build(call, requested, tool, arguments, shared) do
    action_type = Object.get(tool.event, "action_type")
    properties = action_type |> Model.definition() |> Object.get("properties")
    arguments = fix_malformed(arguments, properties)
    # A refused call keeps the tool call as the model sent it.
    original = call

    call =
      call
      |> Object.put("name", tool.name)
      |> Object.put("arguments", PyJSON.encode_spaced!(arguments))

    case security_risk(arguments, tool, shared) do
      {:ok, risk, arguments} ->
        build_validated(
          call,
          original,
          requested,
          tool,
          arguments,
          shared,
          risk,
          action_type,
          properties
        )

      {:error, error, arguments} ->
        error =
          "Error validating tool '#{requested}': #{error}. Parameters provided: #{keys(arguments)}"

        refused(original, requested, error, nil, shared)
    end
  end

  defp build_validated(
         call,
         original,
         requested,
         tool,
         arguments,
         shared,
         risk,
         action_type,
         properties
       ) do
    {summary, arguments} =
      if Object.has_key?(properties, "summary") do
        case Object.get(arguments, "summary") do
          text when is_binary(text) ->
            if String.trim(text) != "",
              do: {String.trim(text), arguments},
              else: {default_summary(tool.name, arguments), arguments}

          _ ->
            {default_summary(tool.name, arguments), arguments}
        end
      else
        {summary, arguments} = Object.pop(arguments, "summary")

        if is_binary(summary) and String.trim(summary) != "",
          do: {summary, arguments},
          else: {default_summary(tool.name, arguments), arguments}
      end

    {input, substitutions} =
      if tool.name == "task_tracker",
        do: TaskTracker.normalize_arguments(arguments),
        else: {arguments, []}

    case Model.validate(action_type, input) do
      {:ok, model} ->
        action = Model.dump(model, :plaintext, exclude_none: true)

        action_event(call, tool.name, shared,
          action: action,
          security_risk: risk,
          summary: summary
        )

      {:error, {:validation, errors}} ->
        errors = Enum.map(errors, &substitute(&1, substitutions))

        error =
          "Error validating tool '#{requested}': #{PyErrors.validation_error(action_type, errors)}. Parameters provided: #{keys(arguments)}"

        details = Enum.map(errors, &PyJSON.object(type: &1.type, loc: &1.loc))
        refused(original, requested, error, details, shared)
    end
  end

  # Agent._extract_security_risk: `security_risk` taken out of the
  # arguments; the action's risk only when an analyzer is set and the tool
  # is not read-only (UNKNOWN otherwise, and when the model left it out).
  # A value that is no SecurityRisk refuses the call.
  @risks ~w(UNKNOWN LOW MEDIUM HIGH)

  defp security_risk(arguments, tool, shared) do
    {raw, arguments} = Object.pop(arguments, "security_risk")
    annotations = Object.get(tool.event, "annotations")
    read_only = match?(%Object{}, annotations) and Object.get(annotations, "readOnlyHint") == true

    cond do
      read_only or not shared.analyzer or raw == nil ->
        {:ok, "UNKNOWN", arguments}

      raw in @risks ->
        {:ok, raw, arguments}

      true ->
        {:error, "#{ActorBox.Skills.YAML.py_repr(raw)} is not a valid SecurityRisk", arguments}
    end
  end

  ## Client tools

  defp client?(tool), do: Object.get(tool.event, "kind") == "ClientTool"

  # A client tool's call: its arguments validated by the model
  # Schema.from_mcp_schema makes of the client's schema (each property's
  # py_type; a required one bare, the others `T | None` defaulting to None;
  # extra keys forbidden). A property named `kind` or starting with `_`
  # (kept as an alias by the SDK) is not ported.
  defp build_client(call, requested, tool, arguments, shared) do
    action_type = Object.get(tool.event, "action_type")
    schema = Object.get(tool.event, "input_schema") || %Object{}

    build_schema(call, requested, tool, arguments, shared, schema, action_type, fn pairs ->
      %Object{pairs: Enum.reject(pairs, fn {_, v} -> v == nil end) ++ [{"kind", action_type}]}
    end)
  end

  # An MCP tool's call (MCPToolDefinition.action_from_arguments): null
  # arguments dropped, the rest validated by the model made of its input
  # schema (`MCP<Name>Action`), the action `MCPToolAction` with the
  # validated values as `data`.
  defp build_mcp(call, requested, tool, arguments, shared) do
    schema = Object.get(tool.mcp.mcp_tool, "inputSchema") || %Object{}
    model = "MCP" <> camel(tool.name) <> "Action"

    build_schema(call, requested, tool, arguments, shared, schema, model, fn pairs ->
      PyJSON.object(
        data: %Object{pairs: Enum.reject(pairs, fn {_, v} -> v == nil end)},
        kind: "MCPToolAction"
      )
    end)
  end

  defp camel(name) do
    name
    |> String.split(~r/[_\-\s]+/, trim: true)
    |> Enum.map_join(&String.capitalize/1)
  end

  defp build_schema(call, requested, tool, arguments, shared, schema, action_type, wrap) do
    own = Object.get(schema, "properties") || %Object{}
    required = Object.get(schema, "required") || []

    # A client tool keeps such a field under an alias (not ported); an MCP
    # tool's model takes it as it is.
    if tool.mcp == nil and
         Enum.any?(own.pairs, fn {k, _} -> k == "kind" or String.starts_with?(k, "_") end) do
      {:not_ported, "#{tool.name} (a parameter named kind or starting with _)"}
    else
      fields =
        Enum.map(own.pairs, fn {k, spec} ->
          type = py_type(if match?(%Object{}, spec), do: spec, else: %Object{})

          if k in required,
            do: {k, type, true},
            else: {k, PyJSON.object(anyOf: [type, PyJSON.object(type: "null")]), false}
        end)

      properties = %Object{pairs: Enum.map(fields, fn {k, type, _} -> {k, type} end)}
      arguments = fix_malformed(arguments, properties)
      original = call

      call =
        call
        |> Object.put("name", tool.name)
        |> Object.put("arguments", PyJSON.encode_spaced!(arguments))

      {risk, arguments} =
        case security_risk(arguments, tool, shared) do
          {:ok, risk, arguments} ->
            {{:ok, risk}, arguments}

          {:error, error, arguments} ->
            {{:error,
              "Error validating tool '#{requested}': #{error}. Parameters provided: #{keys(arguments)}"},
             arguments}
        end

      # _extract_summary: a tool's own `summary` stays in its arguments and,
      # trimmed, is the event's summary too.
      {summary, arguments} =
        if Object.has_key?(properties, "summary") do
          own = Object.get(arguments, "summary")

          if is_binary(own) and String.trim(own) != "",
            do: {String.trim(own), arguments},
            else: {default_summary(tool.name, arguments), arguments}
        else
          {summary, arguments} = Object.pop(arguments, "summary")

          if is_binary(summary) and String.trim(summary) != "",
            do: {summary, arguments},
            else: {default_summary(tool.name, arguments), arguments}
        end

      validated =
        if tool.mcp != nil,
          do: %Object{pairs: Enum.reject(arguments.pairs, fn {_, v} -> v == nil end)},
          else: arguments

      case risk do
        {:error, error} -> {:risk_error, error}
        {:ok, _} -> Model.validate_fields(action_type, fields, validated)
      end
      |> case do
        {:risk_error, error} ->
          refused(original, requested, error, nil, shared)

        {:ok, %Object{pairs: pairs}} ->
          action = wrap.(pairs)
          {:ok, risk} = risk

          action_event(call, tool.name, shared,
            action: action,
            security_risk: risk,
            summary: summary
          )

        {:error, {:validation, errors}} ->
          error =
            "Error validating tool '#{requested}': #{PyErrors.validation_error(action_type, errors)}. Parameters provided: #{keys(arguments)}"

          details = Enum.map(errors, &PyJSON.object(type: &1.type, loc: &1.loc))
          refused(original, requested, error, details, shared)
      end
    end
  end

  # py_type: the JSON Schema type a property is validated as.
  defp py_type(%Object{} = spec) do
    type =
      case Object.get(spec, "type") do
        types when is_list(types) ->
          case Enum.reject(types, &(&1 == "null")) do
            [one] -> one
            _ -> nil
          end

        other ->
          other
      end

    case type do
      "array" ->
        items = Object.get(spec, "items", %Object{})
        inner = if match?(%Object{}, items), do: py_type(items), else: %Object{}
        PyJSON.object(type: "array", items: inner)

      "object" ->
        PyJSON.object(type: "object", additionalProperties: true)

      t when t in ["string", "integer", "number", "boolean"] ->
        PyJSON.object(type: t)

      _ ->
        %Object{}
    end
  end

  defp substitute(error, substitutions) do
    case List.keyfind(substitutions, error.input, 0) do
      {_, original} -> %{error | input: original}
      nil -> error
    end
  end

  defp default_summary(name, arguments), do: "#{name}: #{PyJSON.encode_spaced!(arguments)}"

  defp keys(%Object{} = arguments), do: Validators.py_repr(Object.keys(arguments))

  defp refused(call, tool_name, error, validation_errors, shared) do
    action = action_event(call, Object.get(call, "name"), shared, security_risk: "UNKNOWN")

    details = if validation_errors, do: [validation_errors: validation_errors], else: []

    error_event =
      PyJSON.object(
        [
          id: EventLog.uuid4(),
          timestamp: EventLog.timestamp(),
          source: "agent",
          tool_name: tool_name,
          tool_call_id: Object.get(call, "id"),
          error: error,
          classification: @agent_outcome
        ] ++ details ++ [kind: "AgentErrorEvent"]
      )

    [action, error_event]
  end

  defp action_event(call, tool_name, shared, fields) do
    reasoning =
      if shared.reasoning_content != nil,
        do: [reasoning_content: shared.reasoning_content],
        else: []

    action = if fields[:action], do: [action: fields[:action]], else: []
    response = if shared.response_id, do: [llm_response_id: shared.response_id], else: []
    summary = if fields[:summary], do: [summary: fields[:summary]], else: []

    PyJSON.object(
      [
        id: EventLog.uuid4(),
        timestamp: EventLog.timestamp(),
        source: "agent",
        thought: shared.thought
      ] ++
        reasoning ++
        [thinking_blocks: shared.thinking_blocks] ++
        action ++
        [tool_name: tool_name, tool_call_id: Object.get(call, "id"), tool_call: call] ++
        response ++
        [security_risk: fields[:security_risk]] ++ summary ++ [kind: "ActionEvent"]
    )
  end

  defp drop_nil(%Object{pairs: pairs}),
    do: %Object{pairs: Enum.reject(pairs, fn {_k, v} -> is_nil(v) end)}

  ## Arguments

  # parse_tool_call_arguments.
  defp parse(raw) do
    parsed =
      case PyErrors.json_loads(raw) do
        {:ok, value} ->
          {:ok, value}

        _ ->
          sanitized = sanitize(raw)

          case PyErrors.json_loads(sanitized) do
            {:ok, value} -> {:ok, value}
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, _} -> {:error, "Expecting value: line 1 column 1 (char 0)"}
          end
      end

    case parsed do
      {:ok, %Object{} = object} -> {:ok, normalize_arguments(object)}
      {:ok, _} -> {:ok, %Object{}}
      error -> error
    end
  end

  @escapes %{8 => "\\b", 9 => "\\t", 10 => "\\n", 12 => "\\f", 13 => "\\r"}

  defp sanitize(raw) do
    for <<c::utf8 <- raw>>, into: "" do
      cond do
        c > 0x1F -> <<c::utf8>>
        Map.has_key?(@escapes, c) -> @escapes[c]
        true -> "\\u" <> String.pad_leading(Integer.to_string(c, 16) |> String.downcase(), 4, "0")
      end
    end
  end

  # _normalize_arguments: a security_risk typo renamed (moved last), None
  # values dropped.
  defp normalize_arguments(object) do
    object =
      case Enum.find(@risk_typos, &Object.has_key?(object, &1)) do
        nil ->
          object

        typo ->
          {value, rest} = Object.pop(object, typo)
          rest |> Object.delete("security_risk") |> Object.put("security_risk", value)
      end

    %Object{pairs: Enum.reject(object.pairs, fn {_k, v} -> v == nil end)}
  end

  # normalize_tool_call.
  defp normalize(name, arguments, available) do
    {name, arguments} =
      if name in available do
        {name, arguments}
      else
        base =
          case Regex.run(~r/\A[a-zA-Z_][a-zA-Z0-9_]*/, name || "") do
            [match] -> match
            _ -> name
          end

        target = Map.get(@aliases, base)

        cond do
          base != name and base in available ->
            {base, arguments}

          target != nil and target in available ->
            if target == "terminal" and base in @prefix_aliases do
              original = Object.get(arguments, "command")
              kept = keep_meta(arguments)

              command =
                cond do
                  original in [nil, "", false, 0] ->
                    base

                  original |> py_str() |> String.split(~r/\s+/, trim: true) |> Enum.take(1) == [
                    base
                  ] ->
                    original

                  true ->
                    "#{base} #{py_str(original)}"
                end

              {target, Object.put(kept, "command", command)}
            else
              {target, arguments}
            end

          "terminal" in available ->
            case terminal_fallback(name, arguments) do
              nil -> {name, arguments}
              command -> {"terminal", Object.put(keep_meta(arguments), "command", command)}
            end

          true ->
            {name, arguments}
        end
      end

    if name == "file_editor" do
      cond do
        not Object.has_key?(arguments, "command") and inferred(arguments) != nil ->
          {:ok, name, %Object{pairs: [{"command", inferred(arguments)} | arguments.pairs]}}

        arguments.pairs == [] or
            (not Object.has_key?(arguments, "command") and
               not Enum.any?(@editor_hints, &Object.has_key?(arguments, &1))) ->
          {:error,
           "Cannot infer 'command' for tool '#{name}' from empty arguments #{Validators.py_repr(arguments)}. Expected one of: str_replace, insert, create, view with appropriate arguments (e.g., old_str for str_replace, path for view).",
           name}

        true ->
          {:ok, name, arguments}
      end
    else
      {:ok, name, arguments}
    end
  end

  defp inferred(arguments) do
    cond do
      Object.has_key?(arguments, "old_str") -> "str_replace"
      Object.has_key?(arguments, "insert_line") -> "insert"
      Object.has_key?(arguments, "file_text") -> "create"
      Object.has_key?(arguments, "path") -> "view"
      true -> nil
    end
  end

  defp keep_meta(arguments),
    do: %Object{
      pairs: Enum.filter(arguments.pairs, fn {k, _} -> k in ["security_risk", "summary"] end)
    }

  defp py_str(value) when is_binary(value), do: value
  defp py_str(value), do: Validators.py_repr(value)

  # _maybe_rewrite_as_terminal_command.
  defp terminal_fallback("grep", arguments) do
    pattern = Object.get(arguments, "pattern")

    if is_binary(pattern) and String.trim(pattern) != "" do
      path = Object.get(arguments, "path")
      path = if is_binary(path) and String.trim(path) != "", do: path, else: "."
      include = Object.get(arguments, "include")
      include = if is_binary(include) and String.trim(include) != "", do: include

      parts =
        cond do
          System.find_executable("rg") ->
            ["rg", "-n", "-i", pattern, path, "--sortr=modified"] ++
              if(include, do: ["-g", include], else: [])

          true ->
            ["grep", "-R", "-I", "-n", "-i", pattern, path] ++
              if(include, do: ["--include=#{include}"], else: [])
        end

      Enum.map_join(parts, " ", &shlex_quote/1)
    end
  end

  defp terminal_fallback(name, %Object{pairs: []}) when name in @shell_fallback, do: name
  defp terminal_fallback(_name, _arguments), do: nil

  defp shlex_quote(""), do: "''"

  defp shlex_quote(text) do
    if Regex.match?(~r/[^\w@%+=:,.\/-]/u, text) or not String.match?(text, ~r/\A[\x00-\x7f]*\z/),
      do: "'" <> String.replace(text, "'", "'\"'\"'") <> "'",
      else: text
  end

  # fix_malformed_tool_arguments, with the action's JSON schema standing in
  # for its pydantic fields (a Literal or a model is neither str nor a
  # collection there either).
  defp fix_malformed(arguments, properties) do
    Enum.reduce(properties.pairs, arguments, fn {key, schema}, acc ->
      expected = expected_types(schema)

      case Object.fetch(acc, key) do
        {:ok, value} when is_list(value) ->
          if :str in expected and :list not in expected and :dict not in expected and
               Enum.all?(value, &is_binary/1),
             do: Object.put(acc, key, Enum.join(value)),
             else: acc

        {:ok, value} when is_binary(value) ->
          if :list in expected or :dict in expected,
            do: decode_collection(acc, key, value),
            else: acc

        _ ->
          acc
      end
    end)
  end

  defp expected_types(%Object{} = schema) do
    cond do
      Object.has_key?(schema, "$ref") or Object.has_key?(schema, "enum") or
          Object.has_key?(schema, "const") ->
        [:other]

      true ->
        options =
          (Object.get(schema, "anyOf") || []) ++ (Object.get(schema, "oneOf") || [])

        nested = Enum.flat_map(options, &expected_types/1)

        types =
          case Object.get(schema, "type") do
            type when is_binary(type) -> [type]
            types when is_list(types) -> types
            _ -> []
          end

        nested ++
          Enum.flat_map(types, fn
            "array" -> [:list]
            "object" -> [:dict]
            "string" -> [:str]
            "null" -> []
            other -> [other]
          end)
    end
  end

  defp expected_types(_), do: []

  defp decode_collection(arguments, key, value) do
    case PyJSON.decode(value) do
      {:ok, parsed} when is_list(parsed) or is_struct(parsed, Object) ->
        Object.put(arguments, key, parsed)

      {:ok, _} ->
        arguments

      _ ->
        Enum.find_value(["}", "]"], arguments, fn char ->
          case :binary.matches(value, char) do
            [] ->
              nil

            matches ->
              {at, _} = List.last(matches)

              case PyJSON.decode(binary_part(value, 0, at + 1)) do
                {:ok, parsed} when is_list(parsed) or is_struct(parsed, Object) ->
                  Object.put(arguments, key, parsed)

                _ ->
                  nil
              end
          end
        end)
    end
  end

  ## Running

  @doc """
  `_ActionBatch._truncate_at_finish`: the actions up to the first
  `finish`, and whether there was one.
  """
  def truncate_at_finish(actions) do
    case Enum.find_index(actions, &(Object.get(&1, "tool_name") == "finish")) do
      nil -> {actions, false}
      i -> {Enum.take(actions, i + 1), true}
    end
  end

  @doc """
  Run an `ActionEvent`: its `ObservationEvent`, or an `AgentErrorEvent`.
  `context` has the conversation's `conv_dir`, the workspace's
  `working_dir` and the conversation's `secrets` (`{name, value}` pairs).
  """
  def execute(action_event, context) do
    name = Object.get(action_event, "tool_name")

    # ParallelToolExecutor._run_safe: an executor that raises gives an
    # internal AgentErrorEvent and the run goes on.
    try do
      fault(name)
      run_tool(action_event, name, context)
    rescue
      error ->
        Logger.error("Unexpected error in tool '#{name}': #{Exception.message(error)}")
        tool_error(action_event, name, Exception.message(error), @internal)
    catch
      kind, reason ->
        message = Exception.format_banner(kind, reason)
        Logger.error("Unexpected error in tool '#{name}': #{message}")
        tool_error(action_event, name, message, @internal)
    end
  end

  # A test's fault in one tool's executor (Application env :tool_faults,
  # tool name => function run before it); none outside tests.
  defp fault(name) do
    case Application.get_env(:actor_box, :tool_faults, %{}) do
      %{^name => fault} -> fault.()
      _ -> :ok
    end
  end

  defp tool_error(action_event, name, message, classification) do
    PyJSON.object(
      id: EventLog.uuid4(),
      timestamp: EventLog.timestamp(),
      source: "agent",
      tool_name: name,
      tool_call_id: Object.get(action_event, "tool_call_id"),
      error: "Error executing tool '#{name}': #{message}",
      classification: classification,
      kind: "AgentErrorEvent"
    )
  end

  defp run_tool(action_event, name, context) do
    action = Object.get(action_event, "action")

    client? = String.starts_with?(Object.get(action || %Object{}, "kind") || "", "ClientAction_")
    mcp? = Object.get(action || %Object{}, "kind") == "MCPToolAction"

    observation =
      case name do
        _ when mcp? ->
          ActorBox.MCP.Sessions.call(
            Path.basename(context.conv_dir),
            name,
            Object.get(action, "data") || %Object{}
          )

        _ when client? ->
          # ClientToolExecutor: the client runs it; the agent goes on.
          text_observation("Tool call dispatched to client.", "ClientToolObservation")

        "terminal" ->
          if support("terminal") == :ported do
            case Terminal.run(action, context) do
              {:ok, observation} -> Terminal.dump(observation)
              {:error, message} -> {:value_error, message}
            end
          end

        "finish" ->
          text_observation(Object.get(action, "message"), "FinishObservation")

        "think" ->
          text_observation("Your thought has been logged.", "ThinkObservation")

        "ask_user" ->
          ask_user(action)

        name when name in ["react", "unreact"] ->
          ActorBox.Conversations.Reactions.run(
            name,
            action,
            context.conv_dir,
            context.state,
            context.view
          )

        "task_tracker" ->
          TaskTracker.run(action, context.conv_dir)

        "file_editor" ->
          FileEditor.run(action, context.working_dir, Path.expand(context.conv_dir))

        name when name in @project_tools ->
          ActorBox.Tools.Project.run(name, action, context)

        name when name in @mention_tools ->
          ActorBox.Tools.ConversationMentions.run(name, action, context)

        "invoke_skill" ->
          {observation, _invoked} =
            ActorBox.Tools.InvokeSkill.run(
              action,
              Map.get(context, :skills, []),
              context.working_dir
            )

          observation

        _ ->
          nil
      end

    case observation do
      {:value_error, message} ->
        # A ValueError from the tool: the agent can correct itself.
        tool_error(action_event, name, message, @agent_outcome)

      nil ->
        no_executor(action_event, name)

      observation ->
        observed(action_event, name, mask_model(observation, Terminal.mask_values(context)))
    end
  end

  defp observed(action_event, name, observation) do
    PyJSON.object(
      id: EventLog.uuid4(),
      timestamp: EventLog.timestamp(),
      source: "environment",
      tool_name: name,
      tool_call_id: Object.get(action_event, "tool_call_id"),
      observation: observation,
      action_id: Object.get(action_event, "id"),
      extended_content: [],
      kind: "ObservationEvent"
    )
  end

  defp no_executor(action_event, name) do
    PyJSON.object(
      id: EventLog.uuid4(),
      timestamp: EventLog.timestamp(),
      source: "agent",
      tool_name: name,
      tool_call_id: Object.get(action_event, "tool_call_id"),
      error: "Error executing tool '#{name}': Tool '#{name}' has no executor",
      classification: @internal,
      kind: "AgentErrorEvent"
    )
  end

  # SecretRegistry.mask_secrets_in_model: every string of the observation
  # masked, its `Literal` fields left alone: `kind`, a content part's
  # `type`, a task's `status`, and `command` where it is a literal (every
  # observation here but the terminal's, whose command is the text run).
  defp mask_model(observation, []), do: observation

  defp mask_model(observation, secrets) do
    if Enum.any?(secrets, fn {_, v} -> is_binary(v) and v != "" end) do
      literals =
        if Object.get(observation, "kind") == "TerminalObservation",
          do: ~w(kind type status),
          else: ~w(kind type status command)

      mask_value(observation, secrets, literals)
    else
      observation
    end
  end

  defp mask_value(%Object{pairs: pairs}, secrets, literals) do
    %Object{
      pairs:
        Enum.map(pairs, fn {key, value} ->
          if key in literals, do: {key, value}, else: {key, mask_value(value, secrets, literals)}
        end)
    }
  end

  defp mask_value(list, secrets, literals) when is_list(list),
    do: Enum.map(list, &mask_value(&1, secrets, literals))

  defp mask_value(text, secrets, _literals) when is_binary(text), do: Terminal.mask(text, secrets)
  defp mask_value(other, _secrets, _literals), do: other

  defp text_observation(text, kind, is_error \\ false) do
    PyJSON.object(
      content: [PyJSON.object(cache_prompt: false, type: "text", text: text)],
      is_error: is_error,
      kind: kind
    )
  end

  # AskUserExecutor: the call itself is the question clients show.
  defp ask_user(action) do
    blank? =
      Enum.any?(List.wrap(Object.get(action, "options")), fn option ->
        Validators.py_strip(to_string(Object.get(option, "label") || "")) == ""
      end)

    if blank?,
      do:
        text_observation(
          "Each option needs a nonblank label. Ask again with named options.",
          "AskUserObservation",
          true
        ),
      else:
        text_observation(
          "The question is shown to the user. Your turn ends here; their answer will arrive as their next message.",
          "AskUserObservation"
        )
  end

  @one_turn_ender "Not shown: this response already ends the turn with an earlier call. Ask one question at a time; ask this one after the user answers."

  @doc """
  `_ActionBatch._ends_turn` over a batch's `{action, event}` results:
  whether a call to a tool that ends the turn (`ask_user`) succeeded, and
  the results with every later such success refused, so one response asks
  one question.
  """
  def ends_turn(results) do
    {results, ended} =
      Enum.map_reduce(results, false, fn {action, event}, ended ->
        succeeded =
          Object.get(action, "tool_name") == "ask_user" and
            Object.get(event, "kind") == "ObservationEvent" and
            Object.get(Object.get(event, "observation"), "is_error") != true

        cond do
          not succeeded ->
            {{action, event}, ended}

          not ended ->
            {{action, event}, true}

          true ->
            refused = text_observation(@one_turn_ender, "AskUserObservation", true)
            {{action, Object.put(event, "observation", refused)}, true}
        end
      end)

    {ended, results}
  end

  ## Outcomes

  @doc """
  `get_unmatched_actions` over a branch's events: the actions with an
  action and no recorded (or possible) outcome, in order.
  """
  def unmatched(events) do
    {_, _, _, _, done} =
      Enum.reduce(events, {%{}, %{}, MapSet.new(), nil, MapSet.new()}, &outcome/2)

    Enum.filter(events, fn event ->
      Object.get(event, "kind") == "ActionEvent" and Object.get(event, "action") != nil and
        not MapSet.member?(done, Object.get(event, "id"))
    end)
  end

  # iter_tool_outcome_candidates, keeping every candidate seen.
  defp outcome(event, {actions, calls, resolved, previous, seen}) do
    case Object.get(event, "kind") do
      "ActionEvent" ->
        id = Object.get(event, "id")
        call_id = Object.get(event, "tool_call_id")
        candidates = Map.get(calls, call_id, [])

        candidates =
          case List.last(candidates) do
            nil ->
              candidates

            last ->
              if batch_id(last) != batch_id(event),
                do: Enum.reject(candidates, &MapSet.member?(resolved, Object.get(&1, "id"))),
                else: candidates
          end

        {Map.put(actions, id, event), Map.put(calls, call_id, candidates ++ [event]), resolved,
         event, seen}

      kind when kind in ["AgentErrorEvent", "ObservationEvent", "UserRejectObservation"] ->
        ids =
          case Object.get(event, "action_id") do
            nil ->
              legacy(
                event,
                previous,
                Map.get(calls, Object.get(event, "tool_call_id"), []),
                resolved
              )

            action_id ->
              case Map.get(actions, action_id) do
                nil ->
                  [action_id]

                action ->
                  if Object.get(action, "tool_call_id") == Object.get(event, "tool_call_id"),
                    do: [action_id],
                    else: []
              end
          end

        resolved = if length(ids) == 1, do: MapSet.put(resolved, hd(ids)), else: resolved
        {actions, calls, resolved, event, Enum.into(ids, seen)}

      _ ->
        {actions, calls, resolved, event, seen}
    end
  end

  defp legacy(event, previous, candidates, resolved) do
    if previous != nil and Object.get(previous, "kind") == "ActionEvent" and
         Object.get(previous, "action") == nil and
         Object.get(previous, "tool_call_id") == Object.get(event, "tool_call_id") do
      [Object.get(previous, "id")]
    else
      candidates =
        if length(candidates) > 1 do
          batch = batch_id(List.last(candidates))

          Enum.filter(candidates, fn action ->
            batch_id(action) == batch or not MapSet.member?(resolved, Object.get(action, "id"))
          end)
        else
          candidates
        end

      candidates =
        if length(candidates) > 1 do
          case Enum.filter(
                 candidates,
                 &(Object.get(&1, "tool_name") == Object.get(event, "tool_name"))
               ) do
            [] -> candidates
            named -> named
          end
        else
          candidates
        end

      Enum.map(candidates, &Object.get(&1, "id"))
    end
  end

  @doc "`ActionEvent.llm_batch_id`: the attempt, or the provider's response id."
  def batch_id(action) do
    (Object.get(action, "tool_call") || %Object{}) |> Object.get("attempt_id") ||
      Object.get(action, "llm_response_id")
  end
end
