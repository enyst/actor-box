defmodule ActorBox.Secrets.Egress do
  @moduledoc """
  The checks of `openhands.sdk.secret.egress` that the stores and routes
  make: the opt-in credential gate of the UI's front (`front/EGRESS.md`).

  A protected credential is stored as a reference, `gate:v1:NAME:<43
  base64url characters>`, which only the trusted Node gate can turn into a
  short-lived stand-in. The stores keep references from mixing with
  ordinary values, never hand one to a direct reader, and mark protected
  provider connections with the `ohgate1-` id prefix. A refusal is the
  SDK's `GateError` (`Unprocessable`): 422 with the message as `detail`.
  """

  @scope "gate:v1"
  @slots ~w(GITHUB_TOKEN OPENAI_API_KEY)
  @connection_prefix "ohgate1-"
  @keep "gate:v1:keep"

  @doc "`SCOPE`: the `scope` a protected secret is listed with."
  def scope, do: @scope

  @doc "`CONNECTION_PREFIX`: the id prefix of a protected provider connection."
  def connection_prefix, do: @connection_prefix

  @doc "The reserved value of a description-only PUT of a protected secret."
  def keep, do: @keep

  @doc "`protected`: whether `value` is a gate reference (or the keep value)."
  def protected?(value), do: is_binary(value) and String.starts_with?(value, "gate:v1:")

  @doc "`supports_slot`: a name the gate can hold (a fixed slot or a host grant)."
  def supports_slot?(name),
    do: name in @slots or Regex.match?(~r/\AOH_HOST_[A-Z][A-Z0-9_]{0,31}\z/, name)

  @doc """
  `check_reference`: `:ok` for a reference to `name`'s own slot, else the
  `GateError`.
  """
  def check_reference(value, name) do
    if supports_slot?(name) and is_binary(value) and
         Regex.match?(~r/\Agate:v1:#{name}:[A-Za-z0-9_-]{43}\z/, value),
       do: :ok,
       else: error("Invalid gate reference for this credential.")
  end

  @doc "Whether this server opted in (`OH_EGRESS_SOCKET` set and not empty)."
  def opted_in?, do: System.get_env("OH_EGRESS_SOCKET", "") != ""

  @doc "A `GateError`: `{:error, {:gate, message}}`."
  def error(message), do: {:error, {:gate, message}}

  @doc "The answer to a `GateError`."
  def response(message), do: {:json, 422, %{detail: message}}

  ## The LLM's route through the gate (`LLM._gate_chat_key`, `egress.achat`)

  @gate_model "openai/gpt-4o-mini"
  @lease ~r/\Aohs1_[A-Za-z0-9_-]{43}\z/
  @chat_options ~w(tools tool_choice parallel_tool_calls response_format stop top_p temperature max_completion_tokens max_tokens)
  @mint_timeout 5_000

  @doc """
  `LLM._gate_chat_key`: `nil` for an LLM that is neither on a reserved
  (`ohgate1-`) connection nor holds a reference; `{:ok, reference}` for one
  whose calls go through the gate; a `GateError` for one that holds either
  but cannot use the gate (another model, a base URL, another auth type or
  API mode, streaming, a fallback), or whose reference is not one to the
  OPENAI_API_KEY slot.
  """
  def chat_key(llm) do
    get = &ActorBox.PyJSON.Object.get(llm, &1)
    key = get.("api_key")
    reserved = String.starts_with?(get.("provider_connection_id") || "", @connection_prefix)

    cond do
      not reserved and not protected?(key) ->
        nil

      not reserved or key in [nil, ""] or get.("model") != @gate_model or
        get.("base_url") not in [nil, ""] or get.("auth_type") != "api_key" or
        get.("api_mode") != "chat" or get.("stream") == true or
          get.("fallback_strategy") not in [nil, false] ->
        error(
          "Use a resolved OpenAI gate connection with openai/gpt-4o-mini, " <>
            "chat mode, no streaming, fallback or custom URL."
        )

      true ->
        with :ok <- check_reference(key, "OPENAI_API_KEY"), do: {:ok, key}
    end
  end

  @doc """
  `egress.achat`: a lease minted for `reference` (`POST http://gate/mint`,
  5 s), then the chat call with the lease (`POST
  http://gate/openai/v1/chat/completions`), both over the Unix socket
  `OH_EGRESS_SOCKET`. `body` is the Chat Completions request the adapter
  built: the gate gets its messages and the options it allows (`max_tokens`
  sent as `max_completion_tokens`), for `gpt-4o-mini`. `timeout` (ms)
  bounds each read of the chat call.

  `{:ok, body}` (the gate's answer, a chat completion) or a `GateError`:
  no usable socket path, the gate unreachable or cut off, an answer that is
  not a 200 marked `X-OpenHands-Gate: 1`, or a mint that is no lease.
  """
  def chat(reference, body, timeout) do
    with :ok <- check_reference(reference, "OPENAI_API_KEY"),
         {:ok, path} <- socket(),
         {:ok, token} <- mint_at(path, reference) do
      payload = ActorBox.PyJSON.encode!(gate_body(body))

      case post(path, "/openai/v1/chat/completions", token, payload, timeout) do
        {:ok, response} -> with {:ok, response} <- check(response), do: {:ok, response.body}
        :unavailable -> error("Credential gate unavailable.")
      end
    end
  end

  defp socket do
    path = System.get_env("OH_EGRESS_SOCKET", "")

    if String.starts_with?(path, "/") and not String.contains?(path, <<0>>),
      do: {:ok, path},
      else: error("Protected credentials require a local gate socket.")
  end

  @doc """
  `egress.mint`: a lease for a reference to `name`'s slot, minted by the
  gate (`POST http://gate/mint`, 5 s), or a `GateError`.
  """
  def mint(reference, name) do
    with :ok <- check_reference(reference, name),
         {:ok, path} <- socket(),
         do: mint_at(path, reference)
  end

  @doc "`is_lease`: whether `value` is a lease the gate minted."
  def lease?(value), do: is_binary(value) and Regex.match?(@lease, value)

  defp mint_at(path, reference) do
    case post(path, "/mint", reference, nil, @mint_timeout) do
      {:ok, response} ->
        with {:ok, response} <- check(response) do
          if Regex.match?(@lease, response.body),
            do: {:ok, response.body},
            else: error("Invalid gate response.")
        end

      :unavailable ->
        error("Credential gate unavailable.")
    end
  end

  defp check(%{status: 200, headers: headers} = response) do
    if List.keyfind(headers, "x-openhands-gate", 0) == {"x-openhands-gate", "1"},
      do: {:ok, response},
      else: refused()
  end

  defp check(_response), do: refused()

  defp refused, do: error("Credential gate refused the request. Check scope and registration.")

  # egress._body: model, messages, then the allowed options that are set,
  # in the order of the SDK's call kwargs (the caller's tools and choices,
  # then select_chat_options' sampling defaults and output cap).
  defp gate_body(body) do
    alias ActorBox.PyJSON.Object

    options =
      @chat_options
      |> Enum.flat_map(fn k ->
        case Object.get(body, k) do
          nil -> []
          v -> [{k, v}]
        end
      end)
      |> Enum.map(fn
        {"max_tokens", v} -> {"max_completion_tokens", v}
        pair -> pair
      end)

    %Object{
      pairs: [{"model", "gpt-4o-mini"}, {"messages", Object.get(body, "messages")}] ++ options
    }
  end

  # One HTTP/1.1 request on a fresh connection to the socket (httpx's
  # HTTPTransport(uds=...), its own default headers aside), read to the end
  # of its body (Content-Length or chunked). `:unavailable` for any socket
  # or protocol failure (httpx.HTTPError, OSError).
  defp post(path, target, bearer, payload, timeout) do
    {type, body} = if payload, do: {"content-type: application/json\r\n", payload}, else: {"", ""}

    request = [
      "POST ",
      target,
      " HTTP/1.1\r\nhost: gate\r\naccept: */*\r\n",
      type,
      "authorization: Bearer ",
      bearer,
      "\r\ncontent-length: ",
      Integer.to_string(byte_size(body)),
      "\r\nconnection: close\r\n\r\n",
      body
    ]

    with {:ok, sock} <-
           :gen_tcp.connect(
             {:local, path},
             0,
             [:binary, active: false, packet: :http_bin],
             min(timeout, 30_000)
           ) do
      try do
        with :ok <- :gen_tcp.send(sock, request),
             {:ok, status, headers} <- read_head(sock, timeout, nil, []),
             {:ok, body} <- read_body(sock, headers, timeout) do
          {:ok, %{status: status, headers: headers, body: body}}
        else
          _ -> :unavailable
        end
      after
        :gen_tcp.close(sock)
      end
    else
      _ -> :unavailable
    end
  end

  defp read_head(sock, timeout, status, headers) do
    case :gen_tcp.recv(sock, 0, timeout) do
      {:ok, {:http_response, _version, code, _reason}} ->
        read_head(sock, timeout, code, headers)

      {:ok, {:http_header, _, name, _, value}} ->
        name = name |> to_string() |> String.downcase()
        read_head(sock, timeout, status, headers ++ [{name, value}])

      {:ok, :http_eoh} when is_integer(status) ->
        :ok = :inet.setopts(sock, packet: :raw)
        {:ok, status, headers}

      other ->
        {:error, other}
    end
  end

  defp read_body(sock, headers, timeout) do
    chunked =
      case List.keyfind(headers, "transfer-encoding", 0) do
        {_, value} -> String.downcase(value) =~ "chunked"
        nil -> false
      end

    case List.keyfind(headers, "content-length", 0) do
      _ when chunked ->
        read_chunks(sock, timeout, [])

      {_, length} ->
        case Integer.parse(length) do
          {0, ""} -> {:ok, ""}
          {n, ""} when n > 0 -> :gen_tcp.recv(sock, n, timeout)
          _ -> {:error, :bad_length}
        end

      nil ->
        read_to_close(sock, timeout, [])
    end
  end

  defp read_chunks(sock, timeout, acc) do
    :ok = :inet.setopts(sock, packet: :line)

    with {:ok, line} <- :gen_tcp.recv(sock, 0, timeout),
         [size | _] = String.split(String.trim(line), ";"),
         {n, ""} <- Integer.parse(size, 16) do
      :ok = :inet.setopts(sock, packet: :raw)

      if n == 0 do
        {:ok, IO.iodata_to_binary(acc)}
      else
        with {:ok, data} <- :gen_tcp.recv(sock, n, timeout),
             {:ok, _crlf} <- :gen_tcp.recv(sock, 2, timeout) do
          read_chunks(sock, timeout, [acc, data])
        end
      end
    else
      _ -> {:error, :bad_chunk}
    end
  end

  defp read_to_close(sock, timeout, acc) do
    case :gen_tcp.recv(sock, 0, timeout) do
      {:ok, data} -> read_to_close(sock, timeout, [acc, data])
      {:error, :closed} -> {:ok, IO.iodata_to_binary(acc)}
      error -> error
    end
  end
end
