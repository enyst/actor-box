defmodule ActorBox.LLM.HTTP do
  @moduledoc """
  HTTP for the LLM adapters, on OTP's `:httpc` (no extra dependency), with
  TLS peer verification against the system's CA store.

  `request/2` answers `{:ok, status, headers, body}` (headers lower-cased),
  collecting a 2xx server-sent event stream as the list of its `data:`
  payloads (`[DONE]` left out) when the request streams; or
  `{:error, reason}`. The request runs in the caller's process, so a run
  that is shut down (an interrupt) leaves no reader behind; `:httpc` drops
  the connection when its receiver is gone.
  """

  @doc """
  Send `req` (`ActorBox.LLM.Adapter.http_request`); `timeout` in ms.
  `on_event`, when given, is called with each `data:` payload of a 2xx
  event stream as soon as its event is complete (the answer is still
  parsed from the whole body).
  """
  def request(req, timeout, on_event \\ nil) do
    url = String.to_charlist(req.url)

    {content_type, headers} =
      Enum.reduce(req.headers, {~c"application/json", []}, fn {k, v}, {ct, acc} ->
        if String.downcase(k) == "content-type",
          do: {String.to_charlist(v), acc},
          else: {ct, acc ++ [{String.to_charlist(k), String.to_charlist(v)}]}
      end)

    http_opts = [timeout: timeout, connect_timeout: min(timeout, 30_000), ssl: ssl_opts(req.url)]
    body = IO.iodata_to_binary(req.body)

    case :httpc.request(
           :post,
           {url, headers, content_type, body},
           http_opts,
           [sync: false, stream: :self, body_format: :binary],
           profile()
         ) do
      {:ok, ref} -> receive_response(ref, req.stream, timeout, on_event)
      {:error, reason} -> {:error, reason}
    end
  end

  # The LLM calls' own `:httpc` profile. A kept-alive connection takes a
  # new call only while it is idle (`max_keep_alive_length: 0`): by default
  # httpc queues a call behind one still waiting for its answer on the same
  # host, so a slow call (a held judge, a long completion) would hold up
  # every other conversation's call to that provider.
  defp profile do
    case :inets.start(:httpc, profile: :actor_box_llm) do
      {:ok, _pid} ->
        :ok = :httpc.set_options([max_keep_alive_length: 0, max_sessions: 64], :actor_box_llm)

      {:error, {:already_started, _}} ->
        :ok
    end

    :actor_box_llm
  end

  defp receive_response(ref, stream?, timeout, on_event) do
    receive do
      {:http, {^ref, :stream_start, headers}} ->
        watch = if stream? and on_event, do: {on_event, ""}
        collect(ref, lower(headers), stream?, timeout, [], watch)

      {:http, {^ref, {{_version, status, _reason}, headers, body}}} ->
        {:ok, status, lower(headers), body}

      {:http, {^ref, {:error, reason}}} ->
        {:error, reason}
    after
      timeout ->
        :httpc.cancel_request(ref, :actor_box_llm)
        {:error, :timeout}
    end
  end

  defp collect(ref, headers, stream?, timeout, acc, watch) do
    receive do
      {:http, {^ref, :stream, chunk}} ->
        collect(ref, headers, stream?, timeout, [acc, chunk], watched(watch, chunk))

      {:http, {^ref, :stream_end, _}} ->
        body = IO.iodata_to_binary(acc)

        if stream?,
          do: {:ok, 200, headers, {:events, sse_data(body)}},
          else: {:ok, 200, headers, body}

      {:http, {^ref, {:error, reason}}} ->
        {:error, reason}
    after
      timeout ->
        :httpc.cancel_request(ref, :actor_box_llm)
        {:error, :timeout}
    end
  end

  # The complete events so far go to `on_event`; the rest waits for more.
  defp watched(nil, _chunk), do: nil

  defp watched({on_event, pending}, chunk) do
    text = String.replace(pending <> chunk, "\r\n", "\n")

    case String.split(text, "\n\n") do
      [rest] ->
        {on_event, rest}

      parts ->
        {complete, [rest]} = Enum.split(parts, -1)
        Enum.each(sse_data(Enum.join(complete, "\n\n")), on_event)
        {on_event, rest}
    end
  end

  @doc "The `data:` payloads of an event stream, in order, without `[DONE]`."
  def sse_data(body) do
    body
    |> String.replace("\r\n", "\n")
    |> String.split("\n\n")
    |> Enum.flat_map(fn event ->
      data =
        event
        |> String.split("\n")
        |> Enum.flat_map(fn
          "data:" <> rest -> [String.trim_leading(rest, " ")]
          _ -> []
        end)

      case data do
        [] -> []
        lines -> [Enum.join(lines, "\n")]
      end
    end)
    |> Enum.reject(&(&1 == "[DONE]"))
  end

  defp lower(headers),
    do: Enum.map(headers, fn {k, v} -> {String.downcase(to_string(k)), to_string(v)} end)

  @doc false
  def ssl_opts("https" <> _ = url) do
    host = url |> URI.parse() |> Map.get(:host) |> String.to_charlist()

    [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      server_name_indication: host,
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]
  end

  def ssl_opts(_), do: []
end
