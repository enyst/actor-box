defmodule ActorBox.MCP.Tool do
  @moduledoc """
  An MCP server's tool as the SDK declares it (`MCPToolDefinition`):

  - `event/1` is its `SystemPromptEvent` entry: the description ("No
    description provided" when there is none), `MCPToolAction` and
    `MCPToolObservation`, the SDK's `ToolAnnotations` when the tool has
    annotations (their defaults filled in), the server's tool as sent
    (`mcp_tool`, wire keys, nulls dropped), and `title` (the annotations'
    title, else the name).
  - `openai/2` is `_get_tool_schema`: the input schema through
    `_process_schema_node`, then `security_risk` (unless the tool says it
    is read-only) and `summary` (unless the tool has its own) put first.
  - `observation/2` is `MCPToolObservation.from_call_tool_result`.
  """

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  @summary PyJSON.object(
             type: "string",
             description:
               "A concise summary (approximately 10 words) describing what this specific action does. Focus on the key operation and target. Example: 'List all Python files in current directory'"
           )
  @security_risk PyJSON.object(
                   type: "string",
                   description: "The LLM's assessment of the safety risk of this action.",
                   enum: ["UNKNOWN", "LOW", "MEDIUM", "HIGH"]
                 )

  @fields ~w(name title description inputSchema execution outputSchema icons annotations _meta)
  @nested %{
    "execution" => ~w(taskSupport),
    "annotations" => ~w(title readOnlyHint destructiveHint idempotentHint openWorldHint),
    "icons" => ~w(src mimeType sizes theme)
  }

  @doc """
  A tool from `tools/list` as `mcp.types.Tool` keeps it: its fields in
  the model's order (and its annotations', icons' and execution's),
  unknown keys and nulls dropped. Schemas and `_meta` stay as sent.
  """
  def normalize(%Object{} = tool), do: pick(tool, @fields)

  defp pick(%Object{} = object, fields) do
    pairs =
      for key <- fields,
          value = Object.get(object, key),
          value != nil,
          do: {key, nested(key, value)}

    %Object{pairs: pairs}
  end

  defp nested("icons", icons) when is_list(icons),
    do: Enum.map(icons, fn icon -> nested("icon", icon) end)

  defp nested("icon", %Object{} = icon), do: pick(icon, @nested["icons"])

  defp nested(key, %Object{} = value) when key in ["execution", "annotations"],
    do: pick(value, @nested[key])

  defp nested(_, value), do: value

  @doc "A tool named `name` (the server's, or prefixed `{server}_{tool}`)."
  def rename(%Object{} = mcp_tool, name), do: Object.put(mcp_tool, "name", name)

  @doc "The `SystemPromptEvent` entry."
  def event(%Object{} = mcp_tool) do
    name = Object.get(mcp_tool, "name")
    annotations = Object.get(mcp_tool, "annotations")

    tool_annotations =
      case annotations do
        %Object{} = a ->
          [
            annotations:
              PyJSON.object(
                [title: Object.get(a, "title")]
                |> Enum.reject(fn {_, v} -> v == nil end)
                |> Kernel.++(
                  readOnlyHint: default(a, "readOnlyHint", false),
                  destructiveHint: default(a, "destructiveHint", true),
                  idempotentHint: default(a, "idempotentHint", false),
                  openWorldHint: default(a, "openWorldHint", true)
                )
              )
          ]

        _ ->
          []
      end

    title =
      with %Object{} <- annotations,
           t when is_binary(t) <- Object.get(annotations, "title"),
           do: t,
           else: (_ -> name)

    meta = Object.get(mcp_tool, "_meta")

    PyJSON.object(
      [
        description: Object.get(mcp_tool, "description") || "No description provided",
        action_type: "MCPToolAction",
        observation_type: "MCPToolObservation"
      ] ++
        tool_annotations ++
        if(meta != nil, do: [meta: meta], else: []) ++
        [mcp_tool: drop_nils(mcp_tool), kind: "MCPToolDefinition", title: title]
    )
  end

  defp default(annotations, key, value) do
    case Object.get(annotations, key) do
      nil -> value
      v -> v
    end
  end

  defp drop_nils(%Object{pairs: pairs}),
    do: %Object{pairs: for({k, v} <- pairs, v != nil, do: {k, v})}

  @doc "The Chat Completions function the request declares."
  def openai(%Object{} = mcp_tool) do
    input = Object.get(mcp_tool, "inputSchema") || PyJSON.object(type: "object")
    schema = process(input, Object.get(input, "$defs") || %Object{}, MapSet.new())
    properties = Object.get(schema, "properties") || %Object{}

    read_only? =
      case Object.get(mcp_tool, "annotations") do
        %Object{} = a -> Object.get(a, "readOnlyHint") == true
        _ -> false
      end

    first =
      if(read_only?, do: [], else: [{"security_risk", @security_risk}]) ++
        if Object.has_key?(properties, "summary"),
          do: [{"summary", Object.get(properties, "summary")}],
          else: [{"summary", @summary}]

    rest = Enum.reject(properties.pairs, fn {k, _} -> k in ["security_risk", "summary"] end)
    schema = Object.put(schema, "properties", %Object{pairs: first ++ rest})

    PyJSON.object(
      type: "function",
      function:
        PyJSON.object(
          name: Object.get(mcp_tool, "name"),
          description: Object.get(mcp_tool, "description") || "No description provided",
          parameters: schema
        )
    )
  end

  # _process_schema_node: `$ref` into `$defs` resolved (a cycle shallow),
  # then type, the first non-null anyOf branch, description, an object's
  # properties and required, an array's items, enum.
  defp process(true, _defs, _seen), do: %Object{}
  defp process(false, _defs, _seen), do: PyJSON.object(not: %Object{})

  defp process(%Object{} = node, defs, seen) do
    case Object.get(node, "$ref") do
      "#/$defs/" <> ref = path when is_binary(path) ->
        case Object.get(defs, ref) do
          nil ->
            simplify(node, defs, seen)

          definition ->
            if MapSet.member?(seen, ref) do
              description = if is_map(definition), do: Object.get(definition, "description")

              PyJSON.object(
                [type: "object"] ++ if(description, do: [description: description], else: [])
              )
            else
              process(definition, defs, MapSet.put(seen, ref))
            end
        end

      _ ->
        simplify(node, defs, seen)
    end
  end

  defp process(_other, _defs, _seen), do: %Object{}

  defp simplify(node, defs, seen) do
    result = if Object.has_key?(node, "type"), do: [{"type", Object.get(node, "type")}], else: []

    result =
      case Object.get(node, "anyOf") do
        branches when is_list(branches) ->
          non_null =
            Enum.filter(branches, fn b ->
              b == true or (match?(%Object{}, b) and Object.get(b, "type") != "null")
            end)

          non_null =
            if non_null == [] and Enum.any?(branches, &(&1 == false)), do: [false], else: non_null

          case non_null do
            [first | _] -> merge(result, process(first, defs, seen).pairs)
            [] -> result
          end

        _ ->
          result
      end

    result =
      if Object.has_key?(node, "description"),
        do: merge(result, [{"description", Object.get(node, "description")}]),
        else: result

    node_type = Object.get(node, "type")
    names = if is_list(node_type), do: node_type, else: [node_type]
    non_null = Enum.reject(names, &(&1 == "null"))
    collapsed = if length(non_null) == 1, do: hd(non_null)

    result =
      if "object" in names and Object.has_key?(node, "properties") do
        result = if collapsed == "object", do: merge(result, [{"type", "object"}]), else: result

        props = Object.get(node, "properties") || %Object{}
        processed = %Object{pairs: for({k, v} <- props.pairs, do: {k, process(v, defs, seen)})}
        result = merge(result, [{"properties", processed}])

        if Object.has_key?(node, "required"),
          do: merge(result, [{"required", Object.get(node, "required")}]),
          else: result
      else
        result
      end

    result =
      if "array" in names and Object.has_key?(node, "items") do
        result = if collapsed == "array", do: merge(result, [{"type", "array"}]), else: result

        items =
          case Object.get(node, "items") do
            list when is_list(list) -> Enum.map(list, &process(&1, defs, seen))
            one -> process(one, defs, seen)
          end

        merge(result, [{"items", items}])
      else
        result
      end

    result =
      if Object.has_key?(node, "enum"),
        do: merge(result, [{"enum", Object.get(node, "enum")}]),
        else: result

    %Object{pairs: result}
  end

  # dict.update: a key already there keeps its place.
  defp merge(pairs, new) do
    Enum.reduce(new, pairs, fn {k, v}, acc ->
      if List.keymember?(acc, k, 0),
        do: List.keyreplace(acc, k, 0, {k, v}),
        else: acc ++ [{k, v}]
    end)
  end

  @doc "`MCPToolObservation.from_call_tool_result`."
  def observation(name, %Object{} = result) do
    blocks =
      Enum.flat_map(Object.get(result, "content") || [], fn block ->
        case Object.get(block, "type") do
          "text" ->
            [text(Object.get(block, "text"))]

          "image" ->
            url = "data:#{Object.get(block, "mimeType")};base64,#{Object.get(block, "data")}"
            [PyJSON.object(cache_prompt: false, type: "image", image_urls: [url])]

          _ ->
            []
        end
      end)

    PyJSON.object(
      content: [text("[Tool '#{name}' executed.]") | blocks],
      is_error: Object.get(result, "isError") == true,
      tool_name: name,
      kind: "MCPToolObservation"
    )
  end

  @doc "An error observation (`MCPToolObservation.from_text`, `is_error`)."
  def error(name, message) do
    PyJSON.object(
      content: [text(message)],
      is_error: true,
      tool_name: name,
      kind: "MCPToolObservation"
    )
  end

  defp text(text), do: PyJSON.object(cache_prompt: false, type: "text", text: text)
end
