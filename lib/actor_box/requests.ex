defmodule ActorBox.Requests do
  @moduledoc """
  Request bodies and path parameters validated as FastAPI does for the
  routes whose models live in `ActorBox.Settings.Model`, with the server's
  422 handler: every error under its location (`["body", ...]` or
  `["path", name]`), the input sanitized, a `ValueError`'s message in
  `ctx`. Path errors come first, then body errors, in one answer.
  """

  alias ActorBox.{Body, PyJSON, Redact}
  alias ActorBox.Settings.Model

  @doc """
  Validate `body` as the model `name`: `{:ok, model}`, `{:errors, rendered}`
  (a 422's detail entries) or `{:error, response}` for what the server
  does not answer with a 422.
  """
  def body(name, %PyJSON.Object{} = body) do
    case Model.validate(name, body, %{from_attributes: true}) do
      {:ok, model} -> {:ok, model}
      {:error, {:validation, errors}} -> {:errors, Enum.map(errors, &render_error/1)}
      {:error, {:exception, type, message}} -> {:error, {:unhandled, "#{type}: #{message}"}}
    end
  end

  def body(name, body) when body == nil or is_tuple(body) do
    case Body.validate(name, body) do
      {:error, 422, %PyJSON.Object{} = out} -> {:errors, PyJSON.Object.get(out, "detail")}
      {:error, status, out} -> {:error, {:json, status, out}}
    end
  end

  def body(_name, body) do
    {:errors,
     [
       ActorBox.Schema.render_error(
         %{
           type: "model_attributes_type",
           loc: [],
           msg: "Input should be a valid dictionary or object to extract fields from",
           input: body
         },
         "body"
       )
     ]}
  end

  @doc """
  A string path parameter with `min_length`, `max_length` and `pattern`
  (`$` matching only at the end, as pydantic's Rust regex does): `[]` or
  its one error. Length is checked before the pattern.
  """
  def path_string(param, value, max, pattern) do
    regex = Regex.compile!(String.replace_suffix(pattern, "$", "\\z"), "u")
    length = String.length(value)

    cond do
      length > max ->
        [
          PyJSON.object(
            type: "string_too_long",
            loc: ["path", param],
            msg: "String should have at most #{max} characters",
            input: value,
            ctx: PyJSON.object(max_length: max)
          )
        ]

      length < 1 ->
        [
          PyJSON.object(
            type: "string_too_short",
            loc: ["path", param],
            msg: "String should have at least 1 character",
            input: value,
            ctx: PyJSON.object(min_length: 1)
          )
        ]

      not Regex.match?(regex, value) ->
        [
          PyJSON.object(
            type: "string_pattern_mismatch",
            loc: ["path", param],
            msg: "String should match pattern '#{pattern}'",
            input: value,
            ctx: PyJSON.object(pattern: pattern)
          )
        ]

      true ->
        []
    end
  end

  @doc "The 422 answer for detail entries."
  def unprocessable(errors), do: {:json, 422, PyJSON.object(detail: errors)}

  @doc """
  A pydantic error as the server's 422 handler shows it: under "body", the
  input sanitized, a ValueError's message in ctx.
  """
  def render_error(error) do
    ctx =
      case error do
        %{type: "value_error", msg: "Value error, " <> message} -> PyJSON.object(error: message)
        %{ctx: ctx} -> ctx
        _ -> nil
      end

    pairs = [
      type: error.type,
      loc: ["body" | error.loc],
      msg: error.msg,
      input: Redact.sanitize(Model.dump(error.input, :plaintext))
    ]

    PyJSON.object(if ctx, do: pairs ++ [ctx: ctx], else: pairs)
  end
end
