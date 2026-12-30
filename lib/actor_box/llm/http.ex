defmodule ActorBox.LLM.HTTP do
  @moduledoc """
  HTTP for the LLM adapters, on OTP's `:httpc` (no extra dependency), with
  TLS peer verification against the system's CA store.

  `request/2` answers `{:ok, status, headers, body}` (headers lower-cased),
  collecting a 2xx server-sent event stream as the list of its `data:`
  payloads (`[DONE]` left out) when the request streams; or
  `{:error, reason}`. The answer is read in the caller's process; a caller
  that dies with its call out has the call cancelled (`owned_request/2`).
  """

  alias ActorBox.LLM.HTTPProfile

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

    case owned_request({url, headers, content_type, body}, http_opts) do
      {:ok, ref, owner} ->
        try do
          receive_response(ref, req.stream, timeout, on_event)
        after
          send(owner, :done)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The request is sent by a small owner process that watches the caller:
  # a caller that dies with its call out (a run interrupted, a judge
  # dropped on close) has the call cancelled, and its connection closed,
  # rather than left open until the provider answers. The answer still
  # comes to the caller (`receiver`). The owner watches the caller before
  # the request exists, so no moment leaves a request unowned.
  defp owned_request(request, http_opts) do
    caller = self()
    profile = HTTPProfile.profile()

    {owner, owner_ref} =
      spawn_monitor(fn ->
        watch = Process.monitor(caller)

        case :httpc.request(
               :post,
               request,
               http_opts,
               [sync: false, stream: :self, body_format: :binary, receiver: caller],
               profile
             ) do
          {:ok, ref} ->
            HTTPProfile.out(ref, caller, self())
            send(caller, {:llm_request, self(), {:ok, ref}})

            receive do
              {:DOWN, ^watch, _, _, _} -> :httpc.cancel_request(ref, profile)
              :done -> :ok
            end

            HTTPProfile.ended(ref)

          {:error, reason} ->
            send(caller, {:llm_request, self(), {:error, reason}})
        end
      end)

    receive do
      {:llm_request, ^owner, answer} ->
        Process.demonitor(owner_ref, [:flush])

        case answer do
          {:ok, ref} -> {:ok, ref, owner}
          error -> error
        end

      {:DOWN, ^owner_ref, _, _, reason} ->
        {:error, reason}
    end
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
        :httpc.cancel_request(ref, HTTPProfile.profile())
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
        :httpc.cancel_request(ref, HTTPProfile.profile())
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
