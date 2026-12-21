defmodule ActorBox.Body do
  @moduledoc """
  A JSON request body as FastAPI handles it, in its two steps.

  `read/2` happens before any dependency (so before the dormant gate and
  authentication): an `application/json` or `application/*+json` body is
  parsed with Python's rules; invalid JSON is a 422 `json_invalid` and
  bytes that are not UTF-8 a 400. Any other content type, or none, leaves
  the bytes as they are.

  `validate/2` happens after the dependencies: the parsed body against the
  route's schema, a 422 with the sanitized errors on failure. A body that
  stayed bytes reproduces the Python server's answer exactly: pydantic
  rejects it with the bytes as `input`, and serializing that error fails, so
  the client gets a 500.
  """

  alias ActorBox.{PyJSON, Schema}

  @type parsed :: nil | {:bytes, binary} | term

  @doc "Parse raw body bytes by content type. `{:ok, parsed}` or `{:error, status, body}`."
  @spec read(binary, String.t() | nil) :: {:ok, parsed} | {:error, pos_integer, term}
  def read("", _content_type), do: {:ok, nil}

  def read(bytes, content_type) do
    if json?(content_type) do
      case PyJSON.decode(bytes) do
        {:ok, value} ->
          {:ok, value}

        {:error, :encoding} ->
          {:error, 400, %{"detail" => "There was an error parsing the body"}}

        {:error, %PyJSON.DecodeError{msg: msg, pos: pos}} ->
          error =
            PyJSON.object(
              type: "json_invalid",
              loc: ["body", pos],
              msg: "JSON decode error",
              input: %PyJSON.Object{},
              ctx: PyJSON.object(error: msg)
            )

          {:error, 422, PyJSON.object(detail: [error])}
      end
    else
      {:ok, {:bytes, bytes}}
    end
  end

  # email.message's view of the header: maintype "application" and subtype
  # "json" or "*+json", case-insensitive, parameters ignored.
  defp json?(nil), do: false

  defp json?(content_type) do
    media = content_type |> String.split(";") |> hd() |> String.trim() |> String.downcase()

    case String.split(media, "/") do
      ["application", subtype] -> subtype == "json" or String.ends_with?(subtype, "+json")
      _ -> false
    end
  end

  @doc """
  Validate a parsed body against the component schema `name`. A missing or
  `null` body is pydantic's `missing` at `["body"]`.
  """
  @spec validate(String.t(), parsed) :: {:ok, term} | {:error, pos_integer, term}
  def validate(_name, nil) do
    error = PyJSON.object(type: "missing", loc: ["body"], msg: "Field required", input: nil)
    {:error, 422, PyJSON.object(detail: [error])}
  end

  def validate(_name, {:bytes, _}) do
    {:error, 500,
     PyJSON.object(
       detail: "Internal Server Error",
       exception: "Object of type bytes is not JSON serializable",
       error_id: ActorBox.Wire.uuid_hex()
     )}
  end

  def validate(name, value) do
    case Schema.validate(name, value) do
      {:ok, value} ->
        {:ok, value}

      {:error, errors} ->
        {:error, 422, PyJSON.object(detail: Enum.map(errors, &Schema.render_error(&1, "body")))}
    end
  end
end
