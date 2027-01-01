defmodule ActorBox.Settings.Model do
  @moduledoc """
  The Python server's settings models (`PersistedSettings` and everything
  under it), validated and dumped as pydantic does.

  The structure comes from `priv/python/settings_models.json`, generated
  from pydantic by `scripts/fixtures/gen_settings_schema.py`: the validation
  JSON schema of `PersistedSettings` (types, defaults, unions, bounds, string
  constraints) and, per model, what a JSON schema cannot say: the fields a
  dump leaves out, computed fields, the `extra` policy, `SecretField`
  options, `default_factory` values and the compact MCP serializer. The
  custom validators and migrations the schema cannot express are ported in
  `ActorBox.Settings.Validators` and `ActorBox.Settings.Migrations`.

  A validated model is a `%Model{}`: its fields in declaration order with
  defaults filled, its extra keys (models with `extra="allow"`), and its
  computed values. Dicts stay `PyJSON.Object`s, in insertion order. Secrets
  are held as plaintext strings; the model metadata says which fields are
  secret, so `dump/2` can redact, expose or encrypt them.

  Validation returns `{:ok, model}` or `{:error, reason}`, where reason is
  `{:validation, errors}` (pydantic's errors: `type`, `loc`, `msg`, `input`
  and `ctx` where pydantic has one), `{:exception, type, message}` for what
  Python raises outside pydantic (a `ValueError` from `from_persisted`, a
  `TypeError` from a migration), or `{:decryption, message}` for a stored
  secret no key can decrypt under a strict context
  (`SecretDecryptionError`).
  """

  alias ActorBox.{Cipher, Lax, PyJSON}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.{Migrations, Validators}

  # `explicit_null`: fields set to None explicitly (in `model_fields_set`),
  # which LLM's serializer keeps for `reasoning_effort` under exclude_none.
  defstruct [:name, fields: [], extra: [], computed: %{}, explicit_null: []]

  @type t :: %__MODULE__{
          name: String.t(),
          fields: [{String.t(), term}],
          extra: [{String.t(), term}],
          computed: map
        }

  defmodule MissingCipherError do
    @moduledoc "A dump must encrypt a secret but has no cipher (the SDK's `MissingCipherError`)."
    defexception message:
                   "Cannot encrypt secret: no cipher configured. Set OH_SECRET_KEY environment variable."
  end

  @source "priv/python/settings_models.json"
  @external_resource @source
  {:ok, data} = PyJSON.decode(File.read!(@source))

  root = Object.get(data, "schema")
  defs = Object.get(root, "$defs").pairs |> Map.new()
  @root_name Object.get(data, "root")
  @defs Map.put(defs, @root_name, Object.delete(root, "$defs"))
  @models Object.get(data, "models").pairs
          |> Map.new(fn {name, meta} ->
            {name,
             %{
               fields: Object.get(meta, "fields"),
               aliases: Map.new(Object.get(meta, "aliases").pairs),
               exclude: Object.get(meta, "exclude"),
               exclude_if_none: Object.get(meta, "exclude_if_none"),
               exclude_if_falsy: Object.get(meta, "exclude_if_falsy"),
               computed: Object.get(meta, "computed"),
               extra: Object.get(meta, "extra"),
               secrets:
                 Map.new(Object.get(meta, "secrets").pairs, fn {f, o} ->
                   {f, Map.new(o.pairs, fn {k, v} -> {String.to_atom(k), v} end)}
                 end),
               factories: Map.new(Object.get(meta, "factories").pairs),
               compact: Object.get(meta, "compact"),
               by_name: Object.get(meta, "by_name")
             }}
          end)
  @constants Object.get(data, "constants").pairs |> Map.new()
  @generated_from Object.get(data, "generated_from")

  @redacted @constants["redacted_secret_value"]
  @prefix @constants["fernet_token_prefix"]

  @known_keywords ~w(type properties required additionalProperties items anyOf oneOf discriminator
                     enum const default format minimum exclusiveMinimum maximum exclusiveMaximum
                     minLength maxLength pattern writeOnly $ref x-callable prefixItems
                     minItems maxItems uniqueItems)

  @bounds [
    {"minimum", "ge", "greater_than_equal", "greater than or equal to"},
    {"exclusiveMinimum", "gt", "greater_than", "greater than"},
    {"maximum", "le", "less_than_equal", "less than or equal to"},
    {"exclusiveMaximum", "lt", "less_than", "less than"}
  ]

  # The tag pydantic gives a `str | SecretStr` branch in union errors.
  @secret_str_tag "lax-or-strict[lax=json-or-python[json=function-after[SecretStr(), str],python=union[is-instance[SecretStr],function-after[SecretStr(), str]]],strict=json-or-python[json=function-after[SecretStr(), str],python=union[is-instance[SecretStr],function-after[SecretStr(), str]]]]"

  # Unions with a callable discriminator: pydantic's JSON schema shows them
  # as a bare oneOf. {field, default tag, function name as pydantic names it}.
  @callable_discriminators %{
    "OpenHandsAgentSettings" => {"agent_kind", "openhands", "_agent_settings_discriminator()"},
    "LLMSummarizingCondenserSettings" =>
      {"condenser_kind", "llm_summarizing", "_condenser_settings_discriminator()"},
    "OpenHandsAgentProfile" => {"agent_kind", "openhands", "_agent_profile_discriminator()"}
  }

  # DiscriminatedUnionMixin bases reachable from the models, with the
  # qualified name their errors print.
  @kind_bases Map.new(@constants["kind_bases"].pairs)
  @tool_names Map.new(@constants["tool_names"].pairs)
  @kind_orders Map.new(@constants["kind_orders"].pairs)

  @doc "The constants the generator recorded (schema versions, tool names, ...)."
  def constants, do: @constants

  @doc "The pydantic and package versions the model data was generated from."
  def generated_from, do: @generated_from

  @doc "Whether `name` is a model in the generated data."
  def model?(name), do: Map.has_key?(@models, name)

  @doc false
  def meta(name), do: Map.fetch!(@models, name)

  @doc false
  def definition(name), do: Map.fetch!(@defs, name)

  @doc "Every schema keyword the engine knows; anything else raises."
  def known_keywords, do: @known_keywords

  @doc false
  def all_definitions, do: @defs

  ## Contexts

  @typedoc """
  The pydantic context secret fields read: `cipher` decrypts Fernet tokens
  on load (`cipher_context`), `strict` makes an undecryptable token fail
  instead of reading as unset.
  """
  @type context :: %{
          optional(:cipher) => Cipher.t() | nil,
          optional(:strict) => boolean,
          optional(:from_attributes) => boolean
        }

  ## Entry points

  @doc """
  `PersistedSettings.from_persisted(data, context=...)`: the schema version
  check, then validation, whose before-validator migrates `agent_settings`
  and `conversation_settings`.
  """
  @spec from_persisted(term, context) :: {:ok, t} | {:error, term}
  def from_persisted(data, context \\ %{}) do
    run(fn ->
      with {:ok, data} <- persisted_version(data) do
        validate_model(@root_name, data, context)
      end
    end)
  end

  defp persisted_version(%Object{} = data) do
    current = @constants["persisted_settings_schema_version"]
    version = Object.get(data, "schema_version", 0)
    version = if Validators.truthy?(version), do: version, else: 0

    cond do
      not is_integer(version) ->
        {:error,
         {:exception, "ValueError", "PersistedSettings schema_version must be an integer"}}

      version > current ->
        {:error,
         {:exception, "ValueError",
          "PersistedSettings schema_version #{version} is newer than supported version #{current}"}}

      true ->
        {:ok, Object.put(data, "schema_version", current)}
    end
  end

  defp persisted_version(data), do: {:ok, data}

  @doc """
  Validate `input` as the model `name` (`Model.model_validate(input,
  context=...)`), with no migrations beyond the model's own validators.
  """
  @spec validate(String.t(), term, context) :: {:ok, t} | {:error, term}
  def validate(name, input, context \\ %{}) do
    run(fn -> validate_model(name, input, context) end)
  end

  @doc """
  `validate_agent_settings(data, context=..., persisted=...)`: migrations to
  the current agent-settings schema, then the discriminated union.
  """
  def validate_agent_settings(data, context \\ %{}, opts \\ []) do
    run(fn -> agent_settings(data, context, Keyword.get(opts, :persisted, false), []) end)
  end

  @doc """
  Validate `input` as a union of the models `names` (`TypeAdapter(A | B)`),
  which needs a known discriminator (see `@callable_discriminators`).
  """
  def validate_union(names, input, context \\ %{}) do
    union = PyJSON.object(oneOf: Enum.map(names, &ref_schema/1))
    run(fn -> check(union, input, [], ctx(context)) end)
  end

  @doc """
  Validate `input` as a model made at run time (`create_model`, as
  `Schema.from_mcp_schema` makes a client tool's action): `fields` lists
  `{name, schema, required?}` in order, each schema checked as a field of
  a compiled model is; extra keys are forbidden. `{:ok, values}` (an
  `Object` of every field, nil for an optional one not given) or
  `{:error, {:validation, errors}}`, errors as `validate/3` gives them.
  """
  def validate_fields(name, fields, input) do
    run(fn -> runtime_fields(name, fields, input, ctx(%{})) end)
  end

  defp runtime_fields(_name, fields, %Object{} = data, ctx) do
    results =
      Enum.map(fields, fn {field, schema, required?} ->
        case Object.fetch(data, field) do
          {:ok, value} -> check(schema, value, [field], ctx)
          :error when required? -> fail("missing", [field], "Field required", data)
          :error -> ok(nil)
        end
      end)

    known = MapSet.new(fields, &elem(&1, 0))

    extras =
      for {k, v} <- data.pairs, not MapSet.member?(known, k) do
        fail("extra_forbidden", [k], "Extra inputs are not permitted", v)
      end

    collect(results ++ extras, fn checked ->
      %Object{
        pairs:
          fields
          |> Enum.zip(Enum.take(checked, length(fields)))
          |> Enum.map(fn {{field, _, _}, {_, value, _}} -> {field, value} end)
      }
    end)
  end

  defp runtime_fields(name, _fields, input, _ctx), do: model_type_error(name, input, [])

  @doc "`PersistedSettings()`: every default, with the clock read now."
  def default, do: {:ok, _} = validate(@root_name, %Object{})

  defp run(fun) do
    case fun.() do
      {:ok, value, []} -> {:ok, value}
      {_, _, errors} -> {:error, {:validation, errors}}
      {:ok, value} -> {:ok, value}
      {:value_error, message} -> {:error, {:validation, elem(value_error([], message, nil), 2)}}
      {:error, _} = error -> error
    end
  catch
    {:abort, reason} -> {:error, reason}
    {:nested, errors} -> {:error, {:validation, errors}}
  end

  defp validate_model(name, input, context),
    do: check(ref_schema(name), input, [], ctx(context))

  defp ctx(context),
    do: Map.merge(%{cipher: nil, strict: false, mode: :lax, from_attributes: false}, context)

  defp ref_schema(name), do: PyJSON.object([{"$ref", "#/$defs/" <> name}])

  @doc false
  # The nested validations that the before-validators run (the agent and
  # conversation settings, a Tool during a migration): their errors become
  # the calling model's, at its location.
  def nested!(name, input, context) do
    case check(ref_schema(name), input, [], ctx(context)) do
      {:ok, value, []} -> value
      {_, _, errors} -> throw({:nested, errors})
    end
  end

  @doc false
  def agent_settings(data, context, persisted, loc) do
    case Migrations.agent_settings(data, persisted) do
      {:ok, payload} ->
        payload =
          if Object.get(payload, "agent_kind") == "llm",
            do: Object.put(payload, "agent_kind", "openhands"),
            else: payload

        union =
          PyJSON.object(
            oneOf:
              Enum.map(
                ~w(OpenHandsAgentSettings LLMAgentSettings ACPAgentSettings),
                &ref_schema/1
              )
          )

        check(union, payload, loc, ctx(context))

      {:value_error, message} ->
        {:value_error, message}
    end
  end

  ## Validation

  # check(schema, input, loc, ctx) -> {:ok | :error, value, errors}
  defp check(%Object{} = schema, input, loc, ctx) do
    cond do
      Object.has_key?(schema, "$ref") ->
        "#/$defs/" <> target = Object.get(schema, "$ref")
        check_ref(target, input, loc, ctx)

      Object.has_key?(schema, "anyOf") ->
        any_of(Object.get(schema, "anyOf"), input, loc, ctx)

      Object.has_key?(schema, "oneOf") ->
        one_of(schema, input, loc, ctx)

      Object.has_key?(schema, "const") ->
        literal([Object.get(schema, "const")], input, loc, "literal_error")

      Object.has_key?(schema, "x-callable") ->
        fail("callable_type", loc, "Input should be callable", input)

      Object.has_key?(schema, "enum") ->
        literal(Object.get(schema, "enum"), input, loc, "literal_error")

      true ->
        typed(Object.get(schema, "type"), schema, input, loc, ctx)
    end
  end

  defp check_ref(target, input, loc, ctx) do
    cond do
      Map.has_key?(@kind_bases, target) ->
        kind_union(target, input, loc, ctx)

      Map.has_key?(@models, target) and Object.has_key?(Map.fetch!(@defs, target), "properties") ->
        model(target, input, loc, ctx)

      Object.has_key?(Map.fetch!(@defs, target), "enum") ->
        # An Enum class: pydantic's "enum" error, not "literal_error".
        literal(Object.get(Map.fetch!(@defs, target), "enum"), input, loc, "enum")

      true ->
        check(Map.fetch!(@defs, target), input, loc, ctx)
    end
  end

  # The SDK's DiscriminatedUnionMixin bases: `kind` names the subclass
  # (DiscriminatedUnionMixin._validate_subtype).
  defp kind_union(base, input, loc, ctx) do
    kinds =
      Map.fetch!(@defs, base)
      |> Object.get("oneOf")
      |> Enum.map(fn o ->
        "#/$defs/" <> r = Object.get(o, "$ref")
        r
      end)

    case input do
      %__MODULE__{name: name} = instance when is_binary(name) ->
        if name in kinds, do: ok(instance), else: model_type_error(base, input, loc)

      %Object{} ->
        kind = Object.get(input, "kind")

        cond do
          kind in kinds ->
            model(kind, Object.delete(input, "kind"), loc, ctx)

          # A client tool's action (ClientTool: a model made at run time
          # from the client's schema, validated when the call was made).
          base == "Action" and is_binary(kind) and String.starts_with?(kind, "ClientAction_") ->
            ok(input)

          true ->
            kind = if kind == nil, do: "", else: Validators.py_str(kind)
            order = Map.get(@kind_orders, base) || Enum.sort(kinds)
            expected = "[" <> Enum.map_join(order, ", ", &Validators.py_repr/1) <> "]"

            value_error(
              loc,
              "Unknown kind #{Validators.py_repr(kind)} for #{Map.fetch!(@kind_bases, base)}; Expected one of: #{expected}",
              input
            )
        end

      # Not a mapping: model_type, or under from_attributes (a FastAPI
      # body) model_attributes_type, as for any model.
      _ ->
        model_fields(base, input, loc, ctx)
    end
  end

  defp literal(values, input, loc, type) do
    if Enum.any?(values, &same_literal?(&1, input)) do
      ok(input)
    else
      expected = expected(values)
      fail(type, loc, "Input should be #{expected}", input, PyJSON.object(expected: expected))
    end
  end

  # Literal["x"] matches the string "x" only; True is not 1.
  defp same_literal?(a, b) when is_boolean(a) or is_boolean(b), do: a === b
  defp same_literal?(a, b), do: a == b and is_binary(a) == is_binary(b)

  defp expected([one]), do: Validators.py_repr(one)

  defp expected(values) do
    {init, [last]} = Enum.split(values, -1)
    Enum.map_join(init, ", ", &Validators.py_repr/1) <> " or " <> Validators.py_repr(last)
  end

  # `X | None` is pydantic's nullable schema: X's errors, untagged. Wider
  # unions are smart unions: the first branch that validates strictly wins,
  # then the first that validates in lax mode; otherwise every branch's
  # errors, tagged with the branch.
  defp any_of(options, input, loc, ctx) do
    {nulls, others} = Enum.split_with(options, &(Object.get(&1, "type") == "null"))

    cond do
      nulls != [] and input == nil -> ok(nil)
      match?([_], others) -> check(hd(others), input, loc, ctx)
      true -> smart_union(others, input, loc, ctx)
    end
  end

  defp smart_union(options, input, loc, ctx) do
    strict = Enum.find_value(options, &passing(check(&1, input, loc, %{ctx | mode: :strict})))
    lax = strict || Enum.find_value(options, &passing(check(&1, input, loc, ctx)))

    if lax do
      lax
    else
      errors =
        Enum.flat_map(options, fn option ->
          {_, _, errors} = check(option, input, loc ++ [union_tag(option)], ctx)
          errors
        end)

      {:error, nil, errors}
    end
  end

  defp passing({:ok, _, []} = result), do: result
  defp passing(_), do: nil

  defp union_tag(%Object{} = schema) do
    cond do
      Object.has_key?(schema, "$ref") ->
        "#/$defs/" <> target = Object.get(schema, "$ref")

        if Map.has_key?(@kind_bases, target),
          do: "function-wrap[_validate_subtype()]",
          else: target

      Object.get(schema, "format") == "password" ->
        @secret_str_tag

      Object.has_key?(schema, "const") or Object.has_key?(schema, "enum") ->
        values = Object.get(schema, "enum") || [Object.get(schema, "const")]
        "literal[" <> Enum.map_join(values, ",", &Validators.py_repr/1) <> "]"

      true ->
        case Object.get(schema, "type") do
          "string" -> if Object.get(schema, "format") == "date-time", do: "datetime", else: "str"
          "integer" -> "int"
          "number" -> "float"
          "boolean" -> "bool"
          "array" -> "list[#{item_tag(Object.get(schema, "items"))}]"
          "object" -> "dict[str,#{item_tag(Object.get(schema, "additionalProperties"))}]"
          _ -> "any"
        end
    end
  end

  defp item_tag(nil), do: "any"
  defp item_tag(true), do: "any"
  defp item_tag(schema), do: union_tag(schema)

  defp one_of(schema, input, loc, ctx) do
    options = Object.get(schema, "oneOf")

    refs =
      Enum.map(options, fn o ->
        "#/$defs/" <> r = Object.get(o, "$ref")
        r
      end)

    cond do
      Object.has_key?(schema, "discriminator") ->
        discriminator = Object.get(schema, "discriminator")

        tagged(
          refs,
          Object.get(discriminator, "propertyName"),
          Object.get(discriminator, "mapping"),
          input,
          loc,
          ctx
        )

      match?(%__MODULE__{}, input) and input.name in refs ->
        ok(input)

      key = Enum.find_value(refs, &Map.get(@callable_discriminators, &1)) ->
        callable(refs, key, input, loc, ctx)

      true ->
        raise ArgumentError, "oneOf without a known discriminator at #{inspect(loc)}"
    end
  end

  # A Field(discriminator=...) union. The SDK's DiscriminatedUnionMixin
  # bases (SecretSource) map `kind`, the class name, to each subclass.
  defp tagged(refs, property, mapping, input, loc, ctx) do
    tags =
      if Enum.any?(mapping.pairs, fn {k, _} -> String.contains?(k, "-Input__") end),
        do: Enum.map(refs, &{&1, &1}),
        else: Enum.flat_map(refs, fn ref -> Enum.map(const_tags(ref, property), &{&1, ref}) end)

    discriminator = Validators.py_repr(property)

    case input do
      %__MODULE__{name: name} = model ->
        if name in refs, do: ok(model), else: model_type_error(hd(refs), input, loc)

      %Object{} ->
        case Object.fetch(input, property) do
          :error ->
            fail(
              "union_tag_not_found",
              loc,
              "Unable to extract tag using discriminator #{discriminator}",
              input,
              PyJSON.object(discriminator: discriminator)
            )

          {:ok, tag} ->
            case List.keyfind(tags, tag, 0) do
              {_, ref} ->
                model(ref, input, loc ++ [tag], ctx)

              nil ->
                expected = Enum.map_join(tags, ", ", fn {t, _} -> Validators.py_repr(t) end)

                fail(
                  "union_tag_invalid",
                  loc,
                  "Input tag #{tag_text(tag)} found using #{discriminator} does not match any of the expected tags: #{expected}",
                  input,
                  PyJSON.object(
                    discriminator: discriminator,
                    tag: tag_str(tag),
                    expected_tags: expected
                  )
                )
            end
        end

      _ ->
        fail(
          "model_attributes_type",
          loc,
          "Input should be a valid dictionary or object to extract fields from",
          input
        )
    end
  end

  defp const_tag(ref, property) do
    Map.fetch!(@defs, ref)
    |> Object.get("properties")
    |> Object.get(property)
    |> Object.get("const")
  end

  # A Literal of one value is a const, of several an enum (one tag each).
  defp const_tags(ref, property) do
    schema = Map.fetch!(@defs, ref) |> Object.get("properties") |> Object.get(property)

    if Object.has_key?(schema, "const"),
      do: [Object.get(schema, "const")],
      else: Object.get(schema, "enum")
  end

  defp callable(refs, {field, default, function}, input, loc, ctx) do
    tags = Enum.map(refs, fn ref -> {const_tag(ref, field), ref} end)

    tag =
      case input do
        %Object{} -> Object.get(input, field, default)
        _ -> default
      end

    case List.keyfind(tags, tag, 0) do
      {_, ref} ->
        model(ref, input, loc ++ [tag], ctx)

      # The function answered None: pydantic finds no tag.
      nil when tag == nil ->
        fail(
          "union_tag_not_found",
          loc,
          "Unable to extract tag using discriminator #{function}",
          input,
          PyJSON.object(discriminator: function)
        )

      nil ->
        expected = Enum.map_join(tags, ", ", fn {t, _} -> Validators.py_repr(t) end)

        fail(
          "union_tag_invalid",
          loc,
          "Input tag #{tag_text(tag)} found using #{function} does not match any of the expected tags: #{expected}",
          input,
          PyJSON.object(discriminator: function, tag: tag_str(tag), expected_tags: expected)
        )
    end
  end

  defp tag_text(tag), do: Validators.py_repr(tag_str(tag))
  defp tag_str(tag) when is_binary(tag), do: tag
  defp tag_str(tag), do: Validators.py_str(tag)

  defp typed("object", schema, input, loc, ctx) do
    case Object.get(schema, "additionalProperties", true) do
      %Object{} = values -> dict(values, input, loc, ctx)
      _ -> dict(nil, input, loc, ctx)
    end
  end

  defp typed("array", schema, input, loc, ctx) do
    cond do
      not is_list(input) ->
        fail("list_type", loc, "Input should be a valid list", input)

      Object.has_key?(schema, "prefixItems") ->
        tuple(Object.get(schema, "prefixItems"), input, loc, ctx)

      # pydantic-core stops at the item past max_length: its too_long
      # replaces every item error.
      too_long?(Object.get(schema, "maxItems"), input) ->
        max = Object.get(schema, "maxItems")

        fail(
          "too_long",
          loc,
          "List should have at most #{max} #{plural(max, "item")} after validation, not #{length(input)}",
          input,
          PyJSON.object(field_type: "List", max_length: max, actual_length: length(input))
        )

      true ->
        items = Object.get(schema, "items")

        input
        |> Enum.with_index()
        |> Enum.map(fn {item, i} ->
          if items, do: check(items, item, loc ++ [i], ctx), else: ok(any(item))
        end)
        |> collect(&Enum.map(&1, fn {_, v, _} -> v end))
        |> unique(Object.get(schema, "uniqueItems"))
        |> min_items(Object.get(schema, "minItems"), input, loc)
    end
  end

  defp typed("string", schema, input, loc, ctx) do
    case Object.get(schema, "format") do
      "date-time" ->
        datetime(input, loc, ctx)

      "uuid" ->
        uuid(input, loc)

      "path" when is_binary(input) ->
        ok(ActorBox.Schema.normalize_path(input))

      "path" ->
        fail(
          "path_type",
          loc,
          "Input is not a valid path for <class 'pathlib._local.Path'>",
          input
        )

      format when format in [nil, "password"] ->
        string(schema, input, loc, ctx)
    end
  end

  defp typed("integer", schema, input, loc, ctx), do: scalar(int(input, ctx), schema, input, loc)
  defp typed("number", schema, input, loc, ctx), do: scalar(float(input, ctx), schema, input, loc)
  defp typed("boolean", schema, input, loc, ctx), do: scalar(bool(input, ctx), schema, input, loc)
  defp typed("null", _schema, nil, _loc, _ctx), do: ok(nil)

  defp typed("null", _schema, input, loc, _ctx),
    do: fail("none_required", loc, "Input should be None", input)

  defp typed(nil, _schema, input, _loc, _ctx), do: ok(any(input))

  # A value typed Any. pydantic's JSON-mode dump writes a NaN or infinity
  # there as null (a float-typed field keeps it), so it is held as nil.
  defp any(special) when special in [:nan, :inf, :neg_inf], do: nil

  defp any(%Object{pairs: pairs}),
    do: %Object{pairs: Enum.map(pairs, fn {k, v} -> {k, any(v)} end)}

  defp any(list) when is_list(list), do: Enum.map(list, &any/1)
  defp any(value), do: value

  defp int(v, %{mode: :strict}) when is_integer(v), do: {:ok, v}
  defp int(_, %{mode: :strict}), do: {:error, "int_type", "Input should be a valid integer"}
  defp int(v, _), do: Lax.int(v)

  defp float(v, %{mode: :strict}) when is_number(v) or v in [:nan, :inf, :neg_inf],
    do: Lax.float(v)

  defp float(_, %{mode: :strict}), do: {:error, "float_type", "Input should be a valid number"}
  defp float(v, _), do: Lax.float(v)
  defp bool(v, %{mode: :strict}) when is_boolean(v), do: {:ok, v}
  defp bool(_, %{mode: :strict}), do: {:error, "bool_type", "Input should be a valid boolean"}
  defp bool(v, _), do: Lax.bool(v)

  defp string(schema, input, loc, _ctx) do
    case Lax.str(input) do
      {:ok, value} ->
        with :ok <- length_ok(schema, value, input, loc),
             :ok <- pattern_ok(schema, value, input, loc),
             do: ok(value)

      {:error, type, msg} ->
        fail(type, loc, msg, input)
    end
  end

  defp length_ok(schema, value, input, loc) do
    # pydantic counts code points, not grapheme clusters.
    length = value |> String.codepoints() |> length()
    min = Object.get(schema, "minLength")
    max = Object.get(schema, "maxLength")

    cond do
      min && length < min ->
        fail(
          "string_too_short",
          loc,
          "String should have at least #{min} #{plural(min, "character")}",
          input,
          PyJSON.object(min_length: min)
        )

      max && length > max ->
        fail(
          "string_too_long",
          loc,
          "String should have at most #{max} #{plural(max, "character")}",
          input,
          PyJSON.object(max_length: max)
        )

      true ->
        :ok
    end
  end

  defp plural(1, word), do: word
  defp plural(_, word), do: word <> "s"

  # pydantic matches patterns with Rust's regex crate: `$` is the end of the
  # text, `\d` any Unicode digit, and a match anywhere counts.
  defp pattern_ok(schema, value, input, loc) do
    case Object.get(schema, "pattern") do
      nil ->
        :ok

      pattern ->
        regex = Regex.compile!(pattern, [:unicode, :ucp, :dollar_endonly])

        if Regex.match?(regex, value),
          do: :ok,
          else:
            fail(
              "string_pattern_mismatch",
              loc,
              "String should match pattern '#{pattern}'",
              input,
              PyJSON.object(pattern: pattern)
            )
    end
  end

  # In strict mode (a smart union's first pass) only a datetime is one, so a
  # `datetime | str` union keeps strings as strings. Lax mode parses text and
  # Unix timestamps (`ActorBox.PyDatetime`).
  defp datetime(input, loc, %{mode: :strict}),
    do: fail("datetime_type", loc, "Input should be a valid datetime", input)

  defp datetime(input, loc, _ctx) when is_boolean(input) or is_nil(input),
    do: fail("datetime_type", loc, "Input should be a valid datetime", input)

  defp datetime(input, loc, _ctx) do
    case ActorBox.PyDatetime.parse(input) do
      {:ok, text} -> ok(text)
      {:error, type, msg} -> fail(type, loc, msg, input)
    end
  end

  defp uuid(input, loc) when is_binary(input) do
    case parse_uuid(input) do
      {:ok, hex} ->
        <<a::binary-8, b::binary-4, c::binary-4, d::binary-4, e::binary-12>> = hex
        ok(Enum.join([a, b, c, d, e], "-"))

      {:error, reason} ->
        fail(
          "uuid_parsing",
          loc,
          "Input should be a valid UUID, " <> reason,
          input,
          PyJSON.object(error: reason)
        )
    end
  end

  defp uuid(input, loc),
    do: fail("uuid_type", loc, "UUID input should be a string, bytes or UUID object", input)

  # The `uuid` crate's `Uuid::parse_str`, which pydantic-core calls: 32 hex
  # digits, or the hyphenated form, bare, in braces or after `urn:uuid:`.
  # A failed hyphenated shape is explained from its 36 inner characters;
  # anything else from the whole input (`InvalidUuid::into_err`).
  @doc false
  def parse_uuid(input) do
    hyphenated =
      case input do
        <<s::binary-36>> -> s
        <<"{", s::binary-36, "}">> -> s
        <<"urn:uuid:", s::binary-36>> -> s
        _ -> nil
      end

    cond do
      byte_size(input) == 32 and hex?(input) ->
        {:ok, String.downcase(input)}

      hyphenated != nil and hyphenated_uuid?(hyphenated) ->
        {:ok, hyphenated |> String.replace("-", "") |> String.downcase()}

      hyphenated != nil ->
        {:error, uuid_error(hyphenated)}

      true ->
        {:error, uuid_error(input)}
    end
  end

  defp hex?(s), do: s =~ ~r/\A[0-9a-fA-F]*\z/

  defp hyphenated_uuid?(
         <<a::binary-8, "-", b::binary-4, "-", c::binary-4, "-", d::binary-4, "-", e::binary-12>>
       ),
       do: hex?(a <> b <> c <> d <> e)

  defp hyphenated_uuid?(_), do: false

  defp uuid_error(text) do
    {inner, offset, simple} =
      case text do
        <<"{", rest::binary>> when byte_size(rest) > 0 ->
          if String.ends_with?(rest, "}"),
            do: {binary_part(rest, 0, byte_size(rest) - 1), 1, false},
            else: {text, 0, true}

        <<"urn:uuid:", rest::binary>> ->
          {rest, 9, false}

        _ ->
          {text, 0, true}
      end

    scan = scan_uuid(inner, 0, [])

    case scan do
      {:char, char, index} ->
        "invalid character: found `#{char}` at #{index + offset}"

      {:hyphens, []} when simple ->
        "invalid length: found #{byte_size(text)}"

      {:hyphens, bounds} when length(bounds) != 4 ->
        "invalid group count: expected 5, found #{length(bounds) + 1}"

      {:hyphens, bounds} ->
        starts = [0, 9, 14, 19, 24]
        expected = [8, 4, 4, 4, 12]

        bad =
          Enum.find(0..3, fn i -> Enum.at(bounds, i) != Enum.at(starts, i + 1) - 1 end)

        {group, len} =
          if bad,
            do: {bad, Enum.at(bounds, bad) - Enum.at(starts, bad)},
            else: {4, byte_size(text) - 24}

        "invalid group length in group #{group}: expected #{Enum.at(expected, group)}, found #{len}"
    end
  end

  # Byte offsets of the hyphens, or the first character that is neither a
  # hex digit nor a hyphen.
  defp scan_uuid(<<>>, _index, bounds), do: {:hyphens, Enum.reverse(bounds)}

  defp scan_uuid(<<?-, rest::binary>>, index, bounds),
    do: scan_uuid(rest, index + 1, [index | bounds])

  defp scan_uuid(<<c::utf8, rest::binary>>, index, bounds) do
    if c in ?0..?9 or c in ?a..?f or c in ?A..?F,
      do: scan_uuid(rest, index + 1, bounds),
      else: {:char, <<c::utf8>>, index}
  end

  # A `set[...]`: duplicates dropped. pydantic's JSON dump of a set follows
  # its hash order; the first occurrence order is kept here.
  defp unique({:ok, values, []}, true), do: ok(Enum.uniq(values))
  defp unique(result, _), do: result

  defp min_items({:ok, values, []}, min, input, loc)
       when is_integer(min) and length(values) < min,
       do:
         fail(
           "too_short",
           loc,
           "List should have at least #{min} #{plural(min, "item")} after validation, not #{length(values)}",
           input,
           PyJSON.object(field_type: "List", min_length: min, actual_length: length(values))
         )

  defp min_items(result, _min, _input, _loc), do: result

  defp too_long?(max, input), do: is_integer(max) and length(input) > max

  # A fixed-length `tuple[A, B]`, which JSON holds as a list.
  defp tuple(schemas, input, loc, ctx) do
    if length(input) == length(schemas) do
      input
      |> Enum.zip(schemas)
      |> Enum.with_index()
      |> Enum.map(fn {{item, schema}, i} -> check(schema, item, loc ++ [i], ctx) end)
      |> collect(&Enum.map(&1, fn {_, v, _} -> v end))
    else
      {type, words} =
        if length(input) < length(schemas),
          do: {"too_short", "at least"},
          else: {"too_long", "at most"}

      fail(
        type,
        loc,
        "Tuple should have #{words} #{length(schemas)} items after validation, not #{length(input)}",
        input
      )
    end
  end

  defp scalar({:ok, value}, schema, input, loc), do: bounds(value, schema, input, loc)
  defp scalar({:error, type, msg}, _schema, input, loc), do: fail(type, loc, msg, input)

  defp bounds(value, schema, input, loc) do
    integer? = Object.get(schema, "type") == "integer"

    Enum.find_value(@bounds, ok(value), fn {keyword, ctx_key, type, words} ->
      with limit when limit != nil <- Object.get(schema, keyword),
           false <- within?(value, ctx_key, limit) do
        # pydantic's ctx holds the bound as the field's type: ge=0 on a
        # float field reads 0.0.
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

  defp dict(values, %Object{pairs: pairs}, loc, ctx) do
    pairs
    |> Enum.map(fn {key, value} ->
      if values, do: check(values, value, loc ++ [key], ctx), else: ok(any(value))
    end)
    |> collect(fn results ->
      %Object{pairs: pairs |> Enum.zip(results) |> Enum.map(fn {{k, _}, {_, v, _}} -> {k, v} end)}
    end)
  end

  defp dict(_values, input, loc, _ctx),
    do: fail("dict_type", loc, "Input should be a valid dictionary", input)

  ## Models

  @doc false
  # A nested model_validate inside a validator, at `loc`.
  def nested(name, input, loc, ctx), do: model(name, input, loc, ctx)

  defp model(name, %__MODULE__{name: name} = instance, _loc, _ctx), do: ok(instance)
  # A subclass instance (an agent's RouterLLM, validated by AgentBase).
  defp model("LLM", %__MODULE__{name: "RouterLLM"} = instance, _loc, _ctx), do: ok(instance)

  defp model(name, input, loc, ctx) do
    case before_model(name, input, loc, ctx) do
      {:ok, data} -> model_fields(name, data, loc, ctx)
      {:error, _, _} = error -> error
    end
  end

  # A ValidationError raised inside a validator (a nested model_validate or
  # TypeAdapter) becomes errors of this model: pydantic prefixes their
  # locations with the validator's.
  defp before_model(name, input, loc, ctx) do
    Validators.before_model(name, input, loc, ctx)
  catch
    {:nested, errors} -> {:error, nil, Enum.map(errors, &%{&1 | loc: loc ++ &1.loc})}
  end

  defp model_fields(name, %Object{} = data, loc, ctx) do
    meta = Map.fetch!(@models, name)
    schema = Map.fetch!(@defs, name)
    properties = Object.get(schema, "properties")
    required = Object.get(schema, "required", [])

    fields =
      Enum.map(meta.fields, fn field ->
        wire = Map.get(meta.aliases, field, field)
        field_schema = Object.get(properties, wire)
        # populate_by_name: the alias first, then the field's own name.
        key =
          if meta.by_name and not Object.has_key?(data, wire) and Object.has_key?(data, field),
            do: field,
            else: wire

        floc = loc ++ [key]

        result =
          case field_schema && Object.fetch(data, key) do
            # Not in the JSON schema (SkipJsonSchema: LLM.retry_listener, a
            # callable no JSON can hold): always its default, None.
            nil ->
              ok(nil)

            {:ok, value} ->
              field_value(name, field, field_schema, value, floc, ctx, meta)

            :error ->
              if wire in required,
                do: fail("missing", floc, "Field required", data),
                else: ok(default(meta, field, field_schema))
          end

        {field, result}
      end)

    known =
      MapSet.new(meta.fields, &Map.get(meta.aliases, &1, &1))
      |> MapSet.union(if meta.by_name, do: MapSet.new(meta.fields), else: MapSet.new())

    extras = Enum.reject(data.pairs, fn {k, _} -> MapSet.member?(known, k) end)

    extra_errors =
      if meta.extra == "forbid",
        do:
          Enum.map(extras, fn {k, v} ->
            fail("extra_forbidden", loc ++ [k], "Extra inputs are not permitted", v)
          end),
        else: []

    results = Enum.map(fields, &elem(&1, 1)) ++ extra_errors

    case collect(results, fn _ -> nil end) do
      {:ok, _, []} ->
        instance = %__MODULE__{
          name: name,
          explicit_null: for({k, nil} <- data.pairs, MapSet.member?(known, k), do: k),
          fields: Enum.map(fields, fn {f, {_, v, _}} -> {f, v} end),
          extra:
            if(meta.extra == "allow",
              do: Enum.map(extras, fn {k, v} -> {k, any(v)} end),
              else: []
            )
        }

        name |> Validators.after_model(instance, data, loc, ctx) |> hook_result()

      error ->
        error
    end
  end

  # FastAPI validates request bodies with from_attributes=True, where a
  # nested model given something else is model_attributes_type.
  defp model_fields(_name, input, loc, %{from_attributes: true}),
    do:
      fail(
        "model_attributes_type",
        loc,
        "Input should be a valid dictionary or object to extract fields from",
        input
      )

  defp model_fields(name, input, loc, _ctx), do: model_type_error(name, input, loc)

  defp model_type_error(name, input, loc) do
    fail(
      "model_type",
      loc,
      "Input should be a valid dictionary or instance of #{name}",
      input,
      PyJSON.object(class_name: name)
    )
  end

  defp field_value(model, field, schema, value, loc, ctx, meta) do
    with {:ok, value} <- Validators.before_field(model, field, value, loc),
         {:ok, value} <- secret_input(Map.get(meta.secrets, field), value, loc, ctx),
         {:ok, checked, []} <- check(schema, value, loc, ctx) do
      model |> Validators.after_field(field, checked, value, loc) |> hook_result()
    else
      {:error, _, _} = error -> error
    end
  end

  defp hook_result({:ok, value}), do: ok(value)
  defp hook_result({:error, nil, _} = error), do: error

  defp default(meta, field, field_schema) do
    case Map.fetch(meta.factories, field) do
      {:ok, %Object{pairs: [{"$factory", "now"}]}} ->
        now_iso()

      {:ok, %Object{pairs: [{"$factory", "uuid4"}]}} ->
        ActorBox.Wire.uuid4()

      {:ok, %Object{pairs: [{"$factory", "utcnow"}]}} ->
        ActorBox.PyDatetime.from_ns(System.os_time(:nanosecond))

      {:ok, %Object{pairs: [{"$factory", "uuid4_str"}]}} ->
        ActorBox.Wire.uuid4()

      {:ok, %Object{pairs: [{"$factory", "now_isoformat"}]}} ->
        ActorBox.Conversations.EventLog.timestamp()

      {:ok, %Object{pairs: [{"$factory", "time"}]}} ->
        System.os_time(:microsecond) / 1_000_000

      {:ok, value} ->
        # A factory's value, recorded as the input that validates to it.
        case check(field_schema, value, [], ctx(%{})) do
          {:ok, v, []} ->
            v

          {_, _, errors} ->
            raise ArgumentError, "default for #{field} does not validate: #{inspect(errors)}"
        end

      :error ->
        Object.get(field_schema, "default")
    end
  end

  @doc """
  `datetime.now().astimezone()` as pydantic writes it in JSON: local time
  with its offset (`Z` for UTC), microseconds when there are any.
  """
  def now_iso do
    utc = DateTime.utc_now()
    local = :calendar.local_time()

    offset =
      :calendar.datetime_to_gregorian_seconds(local) -
        :calendar.datetime_to_gregorian_seconds(:calendar.universal_time())

    offset = round(offset / 60) * 60
    local_dt = DateTime.add(utc, offset, :second)
    {micro, _} = utc.microsecond

    base =
      :io_lib.format("~4..0B-~2..0B-~2..0BT~2..0B:~2..0B:~2..0B", [
        local_dt.year,
        local_dt.month,
        local_dt.day,
        local_dt.hour,
        local_dt.minute,
        local_dt.second
      ])
      |> IO.iodata_to_binary()

    frac =
      if micro == 0, do: "", else: "." <> String.pad_leading(Integer.to_string(micro), 6, "0")

    zone =
      if offset == 0 do
        "Z"
      else
        sign = if offset < 0, do: "-", else: "+"
        minutes = div(abs(offset), 60)

        sign <>
          String.pad_leading("#{div(minutes, 60)}", 2, "0") <>
          ":" <> String.pad_leading("#{rem(minutes, 60)}", 2, "0")
      end

    base <> frac <> zone
  end

  ## Secrets on load (SecretField's validator)

  defp secret_input(nil, value, _loc, _ctx), do: {:ok, value}

  # SecretField(from_client=True): a blank or redacted value is a ValueError
  # in the field's validator, so pydantic's value_error at the field.
  defp secret_input(%{map: false, from_client: true}, value, loc, _ctx) when is_binary(value) do
    if unusable?(value),
      do: value_error(loc, "The secret must be a real value, not blank or redacted", value),
      else: {:ok, value}
  end

  defp secret_input(%{map: true} = opts, %Object{pairs: pairs}, _loc, ctx) do
    pairs =
      Enum.flat_map(pairs, fn {key, entry} ->
        cond do
          not secret_entry?(opts, key, entry) ->
            [{key, entry}]

          opts.keep_unusable and unusable?(entry) ->
            [{key, entry}]

          true ->
            case plaintext(opts, entry, ctx) do
              nil -> []
              plain -> [{key, plain}]
            end
        end
      end)

    {:ok, %Object{pairs: pairs}}
  end

  defp secret_input(%{map: true}, value, _loc, _ctx), do: {:ok, value}

  # SecretField(undecryptable="raise") raises a ValueError in the field's
  # validator: pydantic's value_error at the field, next to the others.
  defp secret_input(opts, value, loc, ctx) do
    {:ok, plaintext(opts, value, ctx)}
  catch
    {:secret_value_error, message} -> value_error(loc, message, value)
  end

  defp secret_entry?(%{secret_keys: "is_secret_key"}, key, entry),
    do: is_binary(entry) and ActorBox.Redact.secret_key?(key)

  defp secret_entry?(_opts, _key, entry), do: is_binary(entry)

  defp unusable?(raw) when is_binary(raw), do: Validators.blank?(raw) or raw == @redacted
  defp unusable?(_), do: false

  defp plaintext(_opts, value, _ctx) when not is_binary(value), do: value

  defp plaintext(opts, raw, ctx) do
    cond do
      unusable?(raw) ->
        if opts.from_client,
          do:
            throw(
              {:abort,
               {:exception, "ValueError",
                "The secret must be a real value, not blank or redacted"}}
            ),
          else: nil

      ctx.cipher == nil or not String.starts_with?(raw, @prefix) ->
        raw

      true ->
        case Cipher.decrypt(ctx.cipher, raw) do
          {:ok, plain} -> plain
          :error -> undecryptable(opts, raw, ctx)
        end
    end
  end

  @hint "It was saved under a key that is neither OH_SECRET_KEY nor in OH_PREVIOUS_SECRET_KEYS: restore that key as OH_SECRET_KEY, or add it to OH_PREVIOUS_SECRET_KEYS to rotate to the current key."

  defp undecryptable(opts, raw, ctx) do
    cond do
      opts.undecryptable == "raise" ->
        throw(
          {:secret_value_error,
           "The secret is encrypted but no configured key can decrypt it. " <> @hint}
        )

      ctx.strict ->
        throw(
          {:abort,
           {:decryption, "A stored secret cannot be decrypted with any configured key. " <> @hint}}
        )

      opts.undecryptable == "keep" ->
        raw

      true ->
        nil
    end
  end

  ## Errors

  defp ok(value), do: {:ok, value, []}

  defp collect(results, build) do
    case Enum.flat_map(results, fn {_, _, errors} -> errors end) do
      [] -> {:ok, build.(results), []}
      errors -> {:error, nil, errors}
    end
  end

  @doc false
  def fail(type, loc, msg, input, ctx \\ nil) do
    error = %{type: type, loc: loc, msg: msg, input: input}
    {:error, nil, [if(ctx, do: Map.put(error, :ctx, ctx), else: error)]}
  end

  @doc false
  # A ValueError raised in a validator: pydantic's value_error.
  def value_error(loc, message, input) do
    fail(
      "value_error",
      loc,
      "Value error, " <> message,
      input,
      PyJSON.object(error: "ValueError(" <> Validators.py_repr(message) <> ")")
    )
  end

  @doc """
  An error as pydantic's `errors(include_url=False)` lists it, as JSON
  (models in the input dumped in plaintext).
  """
  def render_error(error) do
    pairs = [
      type: error.type,
      loc: error.loc,
      msg: error.msg,
      input: dump(error.input, :plaintext)
    ]

    pairs = if Map.has_key?(error, :ctx), do: pairs ++ [ctx: error.ctx], else: pairs
    PyJSON.object(pairs)
  end

  ## Dumping

  @typedoc """
  How secrets are written: `:redact` (`"**********"`, the SDK's default and
  `client_context("redact")`), `:plaintext`, or `{:encrypted, cipher}`
  (`cipher_context(cipher)` and `client_context("encrypted", cipher)`,
  which raises `MissingCipherError` without a cipher).
  """
  @type mode :: :redact | :plaintext | {:encrypted, Cipher.t() | nil}

  @doc """
  `model_dump(mode="json", context=...)`: fields in declaration order
  without the excluded ones, then extra keys, then computed fields; secrets
  written per `mode`. Raises `MissingCipherError` when `mode` must encrypt
  without a cipher. `exclude_none: true` leaves out every model field (at
  any depth) whose value is None, as `model_dump(exclude_none=True)` does;
  None values in dicts and lists stay. `by_alias: true` writes aliased
  fields under their alias, as FastAPI's responses do.
  """
  @spec dump(term, mode, keyword) :: term
  def dump(value, mode, opts \\ [])

  def dump(%__MODULE__{name: name} = model, mode, opts) do
    meta = Map.fetch!(@models, name)
    exclude_none = Keyword.get(opts, :exclude_none, false)

    fields =
      for {field, value} <- model.fields,
          field not in meta.exclude,
          value != nil or (field not in meta.exclude_if_none and not exclude_none),
          not (field in meta.exclude_if_falsy and falsy?(value)) do
        key =
          if Keyword.get(opts, :by_alias), do: Map.get(meta.aliases, field, field), else: field

        case Map.fetch(meta.secrets, field) do
          {:ok, opts_} -> {key, write_secret(opts_, value, mode, opts)}
          :error -> {key, dump_field(name, field, value, mode, opts)}
        end
      end

    extra =
      for {k, v} <- model.extra, v != nil or not exclude_none, do: {k, dump(v, mode, opts)}

    computed =
      meta.computed
      |> Enum.map(&{&1, computed(model, &1)})
      |> Enum.reject(fn {_, value} -> value == nil and exclude_none end)

    pairs = fields ++ extra ++ computed

    # LLM._serialize_explicit_null_reasoning_effort: under exclude_none, a
    # reasoning_effort set to None explicitly is written last, as null.
    pairs =
      if exclude_none and name == "LLM" and get(model, "reasoning_effort") == nil and
           "reasoning_effort" in model.explicit_null,
         do: pairs ++ [{"reasoning_effort", nil}],
         else: pairs

    pairs =
      if meta.compact,
        do: Enum.reject(pairs, fn {_, v} -> v == nil or v == %Object{} end),
        else: pairs

    %Object{pairs: pairs}
  end

  def dump(%Object{pairs: pairs}, mode, opts),
    do: %Object{pairs: Enum.map(pairs, fn {k, v} -> {k, dump(v, mode, opts)} end)}

  def dump(list, mode, opts) when is_list(list), do: Enum.map(list, &dump(&1, mode, opts))
  def dump(value, _mode, _opts), do: value

  @mcp_wire_keys %{
    top: %{"input_schema" => "inputSchema", "output_schema" => "outputSchema", "meta" => "_meta"},
    nested: %{
      "annotations" => %{
        "read_only_hint" => "readOnlyHint",
        "destructive_hint" => "destructiveHint",
        "idempotent_hint" => "idempotentHint",
        "open_world_hint" => "openWorldHint"
      },
      "execution" => %{"task_support" => "taskSupport"},
      "icons" => %{"mime_type" => "mimeType"}
    }
  }

  # Skill._serialize_mcp_tools: dump_mcp_config, each server without its
  # None and default fields.
  defp dump_field("Skill", "mcp_tools", %Object{pairs: pairs}, mode, opts),
    do: %Object{
      pairs: Enum.map(pairs, fn {k, server} -> {k, dump_non_default(server, mode, opts)} end)
    }

  # MCPToolDefinition._write_mcp_wire_spelling: the tool always with the
  # MCP spec's keys (_mcp_tool_to_wire_keys).
  defp dump_field("MCPToolDefinition", "mcp_tool", value, mode, opts),
    do: value |> dump(mode, opts) |> wire_keys(@mcp_wire_keys)

  # A RouterLLM in a field declared `LLM` dumps as an LLM (its own fields
  # left out), except where the SDK declares `SerializeAsAny[LLM]`: an
  # agent's `llm` and a router's routes.
  defp dump_field(model, field, %__MODULE__{name: "RouterLLM"} = value, mode, opts)
       when {model, field} not in [
              {"Agent", "llm"},
              {"ACPAgent", "llm"},
              {"RouterLLM", "llms_for_routing"}
            ] do
    llm_fields = Map.fetch!(@models, "LLM").fields

    plain = %{
      value
      | name: "LLM",
        fields: Enum.filter(value.fields, fn {f, _} -> f in llm_fields end)
    }

    dump(plain, mode, opts)
  end

  defp dump_field(_model, _field, value, mode, opts), do: dump(value, mode, opts)

  defp wire_keys(%Object{pairs: pairs}, renames) do
    %Object{
      pairs:
        Enum.map(pairs, fn {k, v} ->
          key = Map.get(renames.top, k, k)

          case renames.nested do
            %{^key => nested} -> {key, wire_keys(v, %{top: nested, nested: %{}})}
            _ -> {key, v}
          end
        end)
    }
  end

  defp wire_keys(list, renames) when is_list(list), do: Enum.map(list, &wire_keys(&1, renames))
  defp wire_keys(value, _renames), do: value

  @doc """
  `model_dump(mode="json", exclude_none=True, exclude_defaults=True)` of a
  model: `dump/3` without the fields (at any depth of nested models) whose
  value is None or the field's default.
  """
  def dump_non_default(%__MODULE__{name: name, fields: fields} = model, mode, opts) do
    properties = @defs |> Map.fetch!(name) |> Object.get("properties", %Object{})

    keep =
      for {field, value} <- fields,
          value != nil,
          not match?(
            {:ok, ^value},
            Object.fetch(Object.get(properties, field, %Object{}), "default")
          ),
          into: MapSet.new(),
          do: field

    %Object{pairs: pairs} = dump(model, mode, opts)

    %Object{
      pairs:
        for {k, v} <- pairs, MapSet.member?(keep, k) do
          case get(model, k) do
            %__MODULE__{} = nested -> {k, dump_non_default(nested, mode, opts)}
            _ -> {k, v}
          end
        end
    }
  end

  defp tool_name(%__MODULE__{name: "ClientTool"} = model), do: get(model, "client_tool_name")

  defp tool_name(%__MODULE__{name: "MCPToolDefinition"} = model) do
    case get(model, "mcp_tool") do
      %__MODULE__{} = tool -> get(tool, "name")
      %Object{} = tool -> Object.get(tool, "name")
      _ -> nil
    end
  end

  defp tool_name(%__MODULE__{name: name}), do: Map.fetch!(@tool_names, name)

  # Python's truthiness, for exclude_if=lambda value: not value.
  defp falsy?(value), do: value in [nil, false, 0, "", [], %Object{}]

  defp computed(%__MODULE__{name: name}, "kind"), do: name

  # ToolDefinition.title: the annotations' title, else the tool's name.
  defp computed(%__MODULE__{name: name} = model, "title")
       when is_map_key(@tool_names, name) or name in ["ClientTool", "MCPToolDefinition"] do
    annotations = get(model, "annotations")
    title = match?(%__MODULE__{}, annotations) && get(annotations, "title")
    if title in [nil, false, ""], do: tool_name(model), else: title
  end

  defp computed(%__MODULE__{computed: computed}, field), do: Map.get(computed, field, false)

  defp write_secret(%{map: true}, nil, _mode, _dump_opts), do: nil

  defp write_secret(%{map: true} = opts, %Object{pairs: pairs}, mode, dump_opts) do
    %Object{
      pairs:
        Enum.map(pairs, fn {key, entry} ->
          cond do
            match?(%__MODULE__{}, entry) -> {key, dump(entry, mode, dump_opts)}
            secret_entry?(opts, key, entry) -> {key, write(opts, entry, mode)}
            true -> {key, dump(entry, mode, dump_opts)}
          end
        end)
    }
  end

  defp write_secret(opts, value, mode, _dump_opts), do: write(opts, value, mode)

  # SecretField.write: redact_as_text writes the placeholder; otherwise the
  # SecretStr is dumped, which pydantic writes as "**********", or "" for
  # an empty one.
  defp write(_opts, nil, _mode), do: nil
  defp write(%{redact_as_text: true}, _value, :redact), do: @redacted
  defp write(_opts, "", :redact), do: ""
  defp write(_opts, _value, :redact), do: @redacted
  defp write(_opts, value, :plaintext), do: value
  defp write(_opts, _value, {:encrypted, nil}), do: raise(MissingCipherError)

  defp write(_opts, value, {:encrypted, cipher}) do
    # Already a token: kept, re-encrypted under the current key when only a
    # previous key can read it.
    # (A token of the empty string does not count: Python tests the
    # decrypted text's truthiness, and encrypts such a token again.)
    if String.starts_with?(value, @prefix) and
         match?({:ok, plain} when plain != "", Cipher.decrypt(cipher, value)) do
      {:ok, token} = Cipher.rotate(cipher, value)
      token
    else
      Cipher.encrypt(cipher, value)
    end
  end

  ## Access

  @doc "A field's value."
  def get(%__MODULE__{fields: fields}, field), do: fields |> List.keyfind(field, 0) |> elem(1)

  @doc "The model with a field replaced (`model_copy(update=...)`, no validation)."
  def put(%__MODULE__{fields: fields} = model, field, value) do
    explicit = List.delete(model.explicit_null, field)
    explicit = if value == nil, do: [field | explicit], else: explicit
    %{model | fields: List.keyreplace(fields, field, 0, {field, value}), explicit_null: explicit}
  end
end
