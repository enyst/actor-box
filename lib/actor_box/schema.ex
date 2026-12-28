defmodule ActorBox.Schema do
  @moduledoc """
  Request-body validation as FastAPI and pydantic do it, driven by the
  contract's own schemas (`priv/contract/openapi.json`, components in
  declaration order).

  `validate/2` takes a value from `ActorBox.PyJSON.decode/1` and returns the
  coerced value, or pydantic's errors in pydantic's order: a model's fields
  in declaration order, then its unknown keys in input order. Each error has
  pydantic's `type`, `loc`, `msg`, `input` and, where pydantic has one,
  `ctx`.

  Only the schema forms the ported routes use are supported; any other
  constraint keyword raises, so a new route cannot silently skip a check.
  Values decode as: models to maps of the fields given, dicts to maps,
  lists to lists, `format: path` strings normalized as `pathlib` does.
  """

  alias ActorBox.{Lax, PyJSON}
  alias ActorBox.PyJSON.Object

  @external_resource "priv/contract/openapi.json"
  {:ok, document} = PyJSON.decode(File.read!("priv/contract/openapi.json"))

  get = fn %Object{pairs: pairs}, key -> List.keyfind(pairs, key, 0, {key, nil}) |> elem(1) end

  @schemas document |> get.("components") |> get.("schemas") |> Map.get(:pairs) |> Map.new()

  @unsupported ~w(pattern minItems maxItems uniqueItems minProperties maxProperties multipleOf
                  oneOf allOf discriminator const)

  @bounds [
    {"minimum", "ge", "greater_than_equal", "greater than or equal to"},
    {"exclusiveMinimum", "gt", "greater_than", "greater than"},
    {"maximum", "le", "less_than_equal", "less than or equal to"},
    {"exclusiveMaximum", "lt", "less_than", "less than"}
  ]

  @doc "Validate `input` against the component schema `name`."
  @spec validate(String.t(), term) :: {:ok, term} | {:error, [map]}
  def validate(name, input) do
    case check(ref(name), input, [], name) do
      {:ok, value, []} -> {:ok, value}
      {_, _, errors} -> {:error, errors}
    end
  end

  @doc "Whether the contract has a component schema `name`."
  def known?(name), do: Map.has_key?(@schemas, name)

  defp ref(name), do: Map.fetch!(@schemas, name)

  defp get(%Object{pairs: pairs}, key, default \\ nil) do
    case List.keyfind(pairs, key, 0) do
      {_, value} -> value
      nil -> default
    end
  end

  defp has?(%Object{pairs: pairs}, key), do: List.keymember?(pairs, key, 0)

  # check(schema, input, loc, ref_name) -> {:ok | :error, value, errors}
  defp check(schema, input, loc, name) do
    for key <- @unsupported,
        has?(schema, key),
        do: raise(ArgumentError, "schema keyword #{key} is not supported yet (#{inspect(loc)})")

    cond do
      has?(schema, "$ref") ->
        "#/components/schemas/" <> target = get(schema, "$ref")
        check(ref(target), input, loc, target)

      has?(schema, "anyOf") ->
        nullable(get(schema, "anyOf"), input, loc)

      has?(schema, "enum") ->
        literal(get(schema, "enum"), input, loc, if(name, do: "enum", else: "literal_error"))

      true ->
        typed(get(schema, "type"), schema, input, loc, name)
    end
  end

  # `X | None`: pydantic reports X's errors with no union tag in the loc.
  defp nullable(options, input, loc) do
    case Enum.split_with(options, &(get(&1, "type") == "null")) do
      {[_null], [schema]} ->
        if input == nil, do: {:ok, nil, []}, else: check(schema, input, loc, nil)

      {[], members} ->
        union(members, input, loc)

      _ ->
        raise ArgumentError,
              "only `X | None` and plain unions are supported yet (#{inspect(loc)})"
    end
  end

  # A smart union of simple members: the first member that accepts the
  # input; otherwise each member's errors, tagged with its type in the loc.
  defp union(members, input, loc) do
    results = Enum.map(members, &{&1, check(&1, input, [], nil)})

    case Enum.find(results, &match?({_, {:ok, _, []}}, &1)) do
      {_, ok} ->
        ok

      nil ->
        errors =
          for {member, {_, _, errors}} <- results,
              error <- errors,
              do: %{error | loc: loc ++ [tag(member) | error.loc]}

        {:error, nil, errors}
    end
  end

  defp tag(member) do
    case get(member, "type") do
      "boolean" -> "bool"
      "string" -> "str"
      "integer" -> "int"
      "number" -> "float"
      "array" -> "list[#{tag(get(member, "items"))}]"
      other -> raise ArgumentError, "union member #{inspect(other)} is not supported yet"
    end
  end

  defp literal(values, input, loc, type) do
    if input in values do
      {:ok, input, []}
    else
      expected = expected(values)
      fail(type, loc, "Input should be #{expected}", input, PyJSON.object(expected: expected))
    end
  end

  defp expected([one]), do: py_repr(one)

  defp expected(values) do
    {init, [last]} = Enum.split(values, -1)
    Enum.map_join(init, ", ", &py_repr/1) <> " or " <> py_repr(last)
  end

  defp py_repr(s) when is_binary(s) do
    if String.contains?(s, "'") and not String.contains?(s, "\""),
      do: "\"" <> String.replace(s, "\\", "\\\\") <> "\"",
      else: "'" <> (s |> String.replace("\\", "\\\\") |> String.replace("'", "\\'")) <> "'"
  end

  defp py_repr(other), do: PyJSON.encode!(other)

  defp typed("object", schema, input, loc, _name) do
    properties = get(schema, "properties")
    additional = get(schema, "additionalProperties", true)

    cond do
      properties != nil or additional == false -> model(schema, input, loc)
      is_struct(additional, Object) -> dict(additional, input, loc)
      true -> dict(nil, input, loc)
    end
  end

  defp typed("array", schema, input, loc, _name) do
    if is_list(input) do
      items = get(schema, "items")

      input
      |> Enum.with_index()
      |> Enum.map(fn {item, i} ->
        if items, do: check(items, item, loc ++ [i], nil), else: {:ok, item, []}
      end)
      |> collect(&Enum.map(&1, fn {_, v, _} -> v end))
    else
      fail("list_type", loc, "Input should be a valid list", input)
    end
  end

  defp typed("string", schema, input, loc, _name) do
    case get(schema, "format") do
      "path" when is_binary(input) ->
        {:ok, normalize_path(input), []}

      "path" ->
        fail(
          "path_type",
          loc,
          "Input is not a valid path for <class 'pathlib._local.Path'>",
          input
        )

      format when format in [nil, "password"] ->
        scalar(Lax.str(input), schema, input, loc)

      format ->
        raise ArgumentError, "string format #{format} is not supported yet (#{inspect(loc)})"
    end
  end

  defp typed("integer", schema, input, loc, _), do: scalar(Lax.int(input), schema, input, loc)
  defp typed("number", schema, input, loc, _), do: scalar(Lax.float(input), schema, input, loc)
  defp typed("boolean", schema, input, loc, _), do: scalar(Lax.bool(input), schema, input, loc)
  defp typed(nil, _schema, input, _loc, _), do: {:ok, input, []}

  defp typed(type, _schema, _input, loc, _),
    do:
      raise(ArgumentError, "schema type #{inspect(type)} is not supported yet (#{inspect(loc)})")

  defp scalar({:ok, value}, schema, input, loc) when is_binary(value),
    do: lengths(value, schema, input, loc)

  defp scalar({:ok, value}, schema, input, loc), do: bounds(value, schema, input, loc)
  defp scalar({:error, type, msg}, _schema, input, loc), do: fail(type, loc, msg, input)

  defp bounds(value, schema, input, loc) do
    integer? = get(schema, "type") == "integer"

    Enum.find_value(@bounds, {:ok, value, []}, fn {keyword, ctx_key, type, words} ->
      with limit when limit != nil <- get(schema, keyword),
           false <- within?(value, ctx_key, limit) do
        limit = if integer?, do: trunc(limit), else: limit * 1.0

        fail(
          type,
          loc,
          "Input should be #{words} #{display(limit)}",
          input,
          PyJSON.object([{ctx_key, limit}])
        )
      else
        _ -> nil
      end
    end)
  end

  defp lengths(value, schema, input, loc) do
    length = String.length(value)
    min = get(schema, "minLength")
    max = get(schema, "maxLength")

    cond do
      min != nil and length < min ->
        fail(
          "string_too_short",
          loc,
          "String should have at least #{min} character#{if min == 1, do: "", else: "s"}",
          input,
          PyJSON.object(min_length: min)
        )

      max != nil and length > max ->
        fail(
          "string_too_long",
          loc,
          "String should have at most #{max} character#{if max == 1, do: "", else: "s"}",
          input,
          PyJSON.object(max_length: max)
        )

      true ->
        {:ok, value, []}
    end
  end

  defp within?(:nan, _, _), do: false
  defp within?(:inf, op, _), do: op in ["ge", "gt"]
  defp within?(:neg_inf, op, _), do: op in ["le", "lt"]
  defp within?(v, "ge", limit), do: v >= limit
  defp within?(v, "gt", limit), do: v > limit
  defp within?(v, "le", limit), do: v <= limit
  defp within?(v, "lt", limit), do: v < limit

  defp display(n) when is_integer(n), do: Integer.to_string(n)
  defp display(f) when f == trunc(f), do: Integer.to_string(trunc(f))
  defp display(f), do: PyJSON.float_repr(f)

  # A model: fields in declaration order, then unknown keys if forbidden.
  defp model(schema, %Object{pairs: pairs} = input, loc) do
    properties = get(schema, "properties", %Object{}).pairs
    required = get(schema, "required", [])
    given = Map.new(pairs)

    fields =
      Enum.flat_map(properties, fn {key, field_schema} ->
        cond do
          Map.has_key?(given, key) -> [{key, check(field_schema, given[key], loc ++ [key], nil)}]
          key in required -> [{key, fail("missing", loc ++ [key], "Field required", input)}]
          true -> []
        end
      end)

    extras =
      if get(schema, "additionalProperties", true) == false do
        known = MapSet.new(properties, &elem(&1, 0))

        for {key, value} <- pairs,
            not MapSet.member?(known, key),
            do:
              {key,
               fail("extra_forbidden", loc ++ [key], "Extra inputs are not permitted", value)}
      else
        []
      end

    (fields ++ extras)
    |> Enum.map(&elem(&1, 1))
    |> collect(fn _ -> Map.new(fields, fn {key, {_, value, _}} -> {key, value} end) end)
  end

  defp model(_schema, input, loc),
    do:
      fail(
        "model_attributes_type",
        loc,
        "Input should be a valid dictionary or object to extract fields from",
        input
      )

  defp dict(values, %Object{pairs: pairs}, loc) do
    pairs
    |> Enum.map(fn {key, value} ->
      if values, do: check(values, value, loc ++ [key], nil), else: {:ok, value, []}
    end)
    |> collect(fn results ->
      pairs |> Enum.zip(results) |> Map.new(fn {{k, _}, {_, v, _}} -> {k, v} end)
    end)
  end

  defp dict(_values, input, loc),
    do: fail("dict_type", loc, "Input should be a valid dictionary", input)

  defp collect(results, build) do
    case Enum.flat_map(results, fn {_, _, errors} -> errors end) do
      [] -> {:ok, build.(results), []}
      errors -> {:error, nil, errors}
    end
  end

  defp fail(type, loc, msg, input, ctx \\ nil) do
    error = %{type: type, loc: loc, msg: msg, input: input}
    {:error, nil, [if(ctx, do: Map.put(error, :ctx, ctx), else: error)]}
  end

  @doc """
  `str(pathlib.PurePosixPath(path))`: repeated slashes and `.` parts
  dropped, no trailing slash, `""` as `"."`, and a leading `//` kept.
  """
  def normalize_path(path) do
    root =
      cond do
        String.starts_with?(path, "//") and not String.starts_with?(path, "///") -> "//"
        String.starts_with?(path, "/") -> "/"
        true -> ""
      end

    parts = path |> String.split("/") |> Enum.reject(&(&1 in ["", "."]))

    case {root, parts} do
      {"", []} -> "."
      _ -> root <> Enum.join(parts, "/")
    end
  end

  @doc """
  An error as FastAPI's 422 shows it: `loc` under `prefix` (`"body"`),
  keys in pydantic's order, the input sanitized as the server's handler
  does.
  """
  def render_error(error, prefix) do
    pairs = [
      type: error.type,
      loc: [prefix | error.loc],
      msg: error.msg,
      input: ActorBox.Redact.sanitize(error.input)
    ]

    pairs = if Map.has_key?(error, :ctx), do: pairs ++ [ctx: error.ctx], else: pairs
    PyJSON.object(pairs)
  end
end
