defmodule ActorBox.MCP.Remote do
  @moduledoc """
  An MCP server over HTTP, as FastMCP reaches a `RemoteMCPServer`: its
  transport (`transport`, else inferred from the URL as
  `infer_transport_type_from_url` does: a path segment `/sse` means the
  older SSE transport, anything else Streamable HTTP), and the headers
  every request carries (the SDK's `_normalize_server_for_fastmcp`: the
  server's `headers`, then its `auth`: an API key under its own header
  name or else as a bearer token, a bearer token, HTTP Basic, extra
  headers).

  The HTTP side runs in small processes that report to the client as
  `{:mcp_http, tag, event}` messages: requests on OTP's `:httpc` (a
  profile of its own), the long-lived event streams on a socket of their
  own, read as they arrive (`:httpc` can hold a streamed body back), both
  with TLS peer verification. Redirects are not followed.

  Not ported: OAuth (`auth` with strategy `oauth2`, refused), a custom
  `httpx.Auth`, the per-server `timeout` and `sse_read_timeout`, and the
  stream resumption of Streamable HTTP (`Last-Event-ID`).
  """

  alias ActorBox.PyJSON.Object

  @doc """
  The transport of `spec` (a plaintext `MCPServer` dump with a `url`):
  `{:ok, %{kind: :http | :sse, url:, headers:}}` or `{:error, message}`.
  """
  def transport(spec) do
    url = to_string(Object.get(spec, "url"))

    with {:ok, kind} <- kind(Object.get(spec, "transport"), url),
         {:ok, headers} <- headers(spec) do
      {:ok, %{kind: kind, url: url, headers: headers}}
    end
  end

  defp kind(transport, url) when transport in ["http", "streamable-http", "shttp"],
    do: if(String.starts_with?(url, "http"), do: {:ok, :http}, else: invalid(:http))

  defp kind("sse", url),
    do: if(String.starts_with?(url, "http"), do: {:ok, :sse}, else: invalid(:sse))

  defp kind(_, url) do
    cond do
      not String.starts_with?(url, "http") -> invalid(:http)
      Regex.match?(~r{/sse(/|\?|&|$)}, URI.parse(url).path || "") -> {:ok, :sse}
      true -> {:ok, :http}
    end
  end

  # The transports' own check (StreamableHttpTransport, SSETransport).
  defp invalid(:http),
    do: {:error, {:exception, "ValueError", "Invalid HTTP/S URL provided for Streamable HTTP."}}

  defp invalid(:sse),
    do: {:error, {:exception, "ValueError", "Invalid HTTP/S URL provided for SSE."}}

  defp headers(spec) do
    base =
      case Object.get(spec, "headers") do
        %Object{pairs: pairs} -> for {k, v} <- pairs, is_binary(v), do: {k, v}
        _ -> []
      end

    case Object.get(spec, "auth") do
      %Object{} = auth ->
        auth_headers(Object.get(auth, "strategy"), auth, base)

      token when is_binary(token) and token != "" ->
        {:ok, put(base, "Authorization", "Bearer " <> token)}

      _ ->
        {:ok, base}
    end
  end

  defp auth_headers("api_key", auth, base) do
    case {Object.get(auth, "value"), Object.get(auth, "header_name")} do
      {value, name} when is_binary(value) and value != "" and is_binary(name) and name != "" ->
        {:ok, put(base, name, value)}

      {value, _} when is_binary(value) and value != "" ->
        {:ok, put(base, "Authorization", "Bearer " <> value)}

      _ ->
        {:ok, base}
    end
  end

  defp auth_headers("bearer", auth, base) do
    case Object.get(auth, "value") do
      value when is_binary(value) and value != "" ->
        {:ok, put(base, "Authorization", "Bearer " <> value)}

      _ ->
        {:ok, base}
    end
  end

  defp auth_headers("basic", auth, base) do
    case {Object.get(auth, "username"), Object.get(auth, "password")} do
      {user, password} when is_binary(user) and is_binary(password) ->
        {:ok, put(base, "Authorization", "Basic " <> Base.encode64("#{user}:#{password}"))}

      _ ->
        {:ok, base}
    end
  end

  defp auth_headers("header", auth, base) do
    case Object.get(auth, "headers") do
      %Object{pairs: pairs} ->
        {:ok,
         Enum.reduce(pairs, base, fn {k, v}, acc ->
           if is_binary(v), do: put(acc, k, v), else: acc
         end)}

      _ ->
        {:ok, base}
    end
  end

  defp auth_headers("oauth2", _auth, _base),
    do: {:error, "Not implemented in actor-box yet: OAuth for MCP servers"}

  defp auth_headers(_, _auth, base), do: {:ok, base}

  @doc "`headers` with `name` set to `value` (names compared without case), in place or at the end."
  def put(headers, name, value) do
    down = String.downcase(name)

    if Enum.any?(headers, fn {k, _} -> String.downcase(k) == down end),
      do:
        Enum.map(headers, fn {k, v} ->
          if String.downcase(k) == down, do: {k, value}, else: {k, v}
        end),
      else: headers ++ [{name, value}]
  end

  @doc "The value of header `name` in lower-cased `headers`, or nil."
  def get(headers, name) do
    Enum.find_value(headers, fn {k, v} -> if k == name, do: v end)
  end

  ## Requests

  @doc """
  POST `body` (a JSON text) to `url` from a process of its own, which
  reports to `client` with `tag`: `{:session, id}` (a session id in the
  answer), `{:message, map}` for each JSON-RPC message it carries (a JSON
  body or an event stream, or the JSON-RPC error of an answer that is not
  2xx), `{:status, status}` for any other answer that is not 2xx and for
  202, `{:failed, reason}` when no answer came, and `:done` last.
  """
  def post(client, url, headers, body, tag) do
    spawn(fn ->
      ref = Process.monitor(client)

      case open(:post, url, headers, body) do
        {:ok, conn, status, head, rest} -> answer(conn, client, tag, ref, status, head, rest)
        {:error, reason} -> send(client, {:mcp_http, tag, {:failed, reason}})
      end

      send(client, {:mcp_http, tag, :done})
    end)

    :ok
  end

  # The answer to a POST, read as it arrives: an event stream's messages
  # are passed on one by one and the stream is left once it carries a
  # response (`_handle_sse_event`); a JSON body is read whole.
  defp answer(conn, client, tag, ref, status, head, rest) do
    case get(head, "mcp-session-id") do
      nil -> :ok
      id -> send(client, {:mcp_http, tag, {:session, id}})
    end

    chunked = chunked?(head)
    type = String.downcase(get(head, "content-type") || "")

    cond do
      # A JSON-RPC error in the body of a rejection is the answer.
      status not in 200..299 ->
        error =
          with true <- String.starts_with?(type, "application/json"),
               {:ok, text} <- read_body(conn, head, chunked, rest),
               {:ok, %Object{} = msg} <- ActorBox.PyJSON.decode(text),
               %Object{} <- Object.get(msg, "error"),
               false <- Object.has_key?(msg, "result"),
               do: msg,
               else: (_ -> nil)

        close(conn)

        if error,
          do: send(client, {:mcp_http, tag, {:message, Object.put(error, "id", tag)}}),
          else: send(client, {:mcp_http, tag, {:status, status}})

      status == 202 ->
        close(conn)
        send(client, {:mcp_http, tag, {:status, 202}})

      String.starts_with?(type, "text/event-stream") ->
        stream_loop(conn, client, tag, ref, chunked, rest, "", :response)

      true ->
        case read_body(conn, head, chunked, rest) do
          {:ok, ""} -> :ok
          {:ok, text} -> message(client, tag, text)
          {:error, reason} -> send(client, {:mcp_http, tag, {:failed, reason}})
        end

        close(conn)
    end
  end

  defp read_body(conn, head, chunked, rest) do
    case {chunked, get(head, "content-length")} do
      {true, _} ->
        read_chunked(conn, rest, "")

      {false, nil} ->
        read_all(conn, rest)

      {false, length} ->
        read_exact(conn, rest, String.to_integer(length))
    end
  end

  defp read_exact(_conn, acc, length) when byte_size(acc) >= length,
    do: {:ok, binary_part(acc, 0, length)}

  defp read_exact(conn, acc, length) do
    case conn_recv(conn, 300_000) do
      {:ok, data} -> read_exact(conn, acc <> data, length)
      error -> error
    end
  end

  defp read_all(conn, acc) do
    case conn_recv(conn, 300_000) do
      {:ok, data} -> read_all(conn, acc <> data)
      {:error, :closed} -> {:ok, acc}
      error -> error
    end
  end

  defp read_chunked(conn, raw, acc) do
    case dechunk(raw, "") do
      {data, _rest, true} ->
        {:ok, acc <> data}

      {data, rest, false} ->
        case conn_recv(conn, 300_000) do
          {:ok, more} -> read_chunked(conn, rest <> more, acc <> data)
          error -> error
        end
    end
  end

  @doc """
  GET the event stream at `url` from a process of its own, reporting
  `{:http_status, status, reason}` (not 200), `{:failed, reason}`, `{:event, name,
  data}` for each event (`message` when unnamed), then `:done` when the
  stream ends. The process ends with `client`.
  """
  def stream(client, url, headers, tag) do
    spawn(fn ->
      ref = Process.monitor(client)

      case open(:get, url, headers, nil) do
        {:ok, conn, 200, head, rest} ->
          stream_loop(conn, client, tag, ref, chunked?(head), rest, "", :events)

        {:ok, conn, status, head, _rest} ->
          close(conn)
          send(client, {:mcp_http, tag, {:http_status, status, get(head, ":reason") || ""}})

        {:error, reason} ->
          send(client, {:mcp_http, tag, {:failed, reason}})
      end

      send(client, {:mcp_http, tag, :done})
    end)

    :ok
  end

  @doc "DELETE `url` (the session's end), waiting at most five seconds."
  def delete(url, headers) do
    :httpc.request(
      :delete,
      {String.to_charlist(url), charlist_headers(headers)},
      [timeout: 5000, connect_timeout: 5000, autoredirect: false] ++ ssl(url),
      [body_format: :binary],
      profile()
    )

    :ok
  catch
    _, _ -> :ok
  end

  defp message(client, tag, text) do
    case ActorBox.PyJSON.decode(text) do
      {:ok, %Object{} = msg} ->
        send(client, {:mcp_http, tag, {:message, msg}})

      {:ok, list} when is_list(list) ->
        for m <- list, do: send(client, {:mcp_http, tag, {:message, m}})

      _ ->
        :ok
    end
  end

  # A request on a socket of its own, its answer read as it arrives
  # (`:httpc` may hold a streamed body back): `{:ok, conn, status,
  # headers, rest}` once the status line and headers are in, `rest` the
  # body's first bytes. One request per connection.
  defp open(method, url, headers, body) do
    uri = URI.parse(url)
    target = (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")
    host = uri.host
    port = uri.port || if(uri.scheme == "https", do: 443, else: 80)

    extra =
      case method do
        :get -> ["cache-control: no-store"]
        _ -> ["content-length: #{byte_size(body)}"]
      end

    lines =
      [
        "#{method |> to_string() |> String.upcase()} #{target} HTTP/1.1",
        "host: #{host}#{if uri.port, do: ":#{uri.port}", else: ""}",
        "connection: close"
      ] ++
        extra ++ for({k, v} <- headers, do: "#{k}: #{v}") ++ ["", ""]

    with {:ok, conn} <- connect(uri.scheme, host, port),
         :ok <- conn_send(conn, Enum.join(lines, "\r\n") <> (body || "")),
         {:ok, status, head, rest} <- read_head(conn, "") do
      {:ok, conn, status, head, rest}
    end
  end

  defp chunked?(head),
    do: String.contains?(String.downcase(get(head, "transfer-encoding") || ""), "chunked")

  defp connect("https", host, port) do
    case :ssl.connect(
           String.to_charlist(host),
           port,
           [:binary, active: false] ++ ActorBox.LLM.HTTP.ssl_opts("https://" <> host),
           30_000
         ) do
      {:ok, socket} -> {:ok, {:ssl, socket}}
      error -> error
    end
  end

  defp connect(_, host, port) do
    case :gen_tcp.connect(String.to_charlist(host), port, [:binary, active: false], 30_000) do
      {:ok, socket} -> {:ok, {:tcp, socket}}
      error -> error
    end
  end

  defp conn_send({:tcp, s}, data), do: :gen_tcp.send(s, data)
  defp conn_send({:ssl, s}, data), do: :ssl.send(s, data)

  defp conn_recv({:tcp, s}, timeout), do: :gen_tcp.recv(s, 0, timeout)
  defp conn_recv({:ssl, s}, timeout), do: :ssl.recv(s, 0, timeout)

  defp close({:tcp, s}), do: :gen_tcp.close(s)
  defp close({:ssl, s}), do: :ssl.close(s)

  defp read_head(conn, acc) do
    case :binary.split(acc, "\r\n\r\n") do
      [head, rest] ->
        [status_line | header_lines] = String.split(head, "\r\n")

        {status, reason} =
          case String.split(status_line, " ", parts: 3) do
            [_, code, reason] -> {String.to_integer(code), reason}
            [_, code] -> {String.to_integer(code), ""}
            _ -> {0, ""}
          end

        # The reason phrase rides along as the pseudo-header ":reason".
        headers =
          [{":reason", reason}] ++
            for line <- header_lines,
                [k, v] = String.split(line, ":", parts: 2),
                do: {String.downcase(String.trim(k)), String.trim(v)}

        {:ok, status, headers, rest}

      [_] ->
        case conn_recv(conn, 30_000) do
          {:ok, data} -> read_head(conn, acc <> data)
          error -> error
        end
    end
  end

  # Polls the socket so that the client's end is noticed. `:events`
  # passes every event on (a GET stream); `:response` passes the messages
  # on and stops after a response (a POST's answer).
  defp stream_loop(conn, client, tag, ref, chunked, raw, buffer, mode) do
    {data, raw, ended} = if chunked, do: dechunk(raw, ""), else: {raw, "", false}
    {events, buffer} = events(buffer <> data)
    answered = deliver_events(events, client, tag, mode)

    if ended or answered do
      close(conn)
    else
      receive do
        {:DOWN, ^ref, _, _, _} -> close(conn)
      after
        0 ->
          case conn_recv(conn, 200) do
            {:ok, more} ->
              stream_loop(conn, client, tag, ref, chunked, raw <> more, buffer, mode)

            {:error, :timeout} ->
              stream_loop(conn, client, tag, ref, chunked, raw, buffer, mode)

            {:error, _closed} ->
              close(conn)
          end
      end
    end
  end

  defp deliver_events(events, client, tag, :events) do
    for {name, d} <- events, do: send(client, {:mcp_http, tag, {:event, name, d}})
    false
  end

  defp deliver_events(events, client, tag, :response) do
    Enum.reduce(events, false, fn
      {"message", data}, answered when data != "" ->
        case ActorBox.PyJSON.decode(data) do
          {:ok, %Object{} = msg} ->
            send(client, {:mcp_http, tag, {:message, msg}})
            answered or Object.has_key?(msg, "result") or Object.has_key?(msg, "error")

          _ ->
            answered
        end

      _, answered ->
        answered
    end)
  end

  # The data of the complete chunks at the start of `raw`, what is left,
  # and whether the last chunk came.
  defp dechunk(raw, acc) do
    with [size_line, rest] <- :binary.split(raw, "\r\n"),
         {size, _} <- Integer.parse(size_line, 16) do
      cond do
        size == 0 ->
          {acc, "", true}

        byte_size(rest) >= size + 2 ->
          dechunk(
            binary_part(rest, size + 2, byte_size(rest) - size - 2),
            acc <> binary_part(rest, 0, size)
          )

        true ->
          {acc, raw, false}
      end
    else
      _ -> {acc, raw, false}
    end
  end

  @doc """
  The complete events at the start of `buffer` (`{name, data}`, `message`
  when unnamed, data lines joined with newlines) and what is left.
  """
  def events(buffer) do
    parts = buffer |> String.replace("\r\n", "\n") |> String.split("\n\n")
    {complete, [rest]} = Enum.split(parts, -1)

    events =
      for block <- complete, block != "" do
        lines = String.split(block, "\n")

        name =
          Enum.find_value(lines, "message", fn
            "event:" <> name -> String.trim(name)
            _ -> nil
          end)

        data =
          for("data:" <> d <- lines, do: String.replace_prefix(d, " ", ""))
          |> Enum.join("\n")

        {name, data}
      end

    {events, rest}
  end

  # An `:httpc` profile for MCP, started once.
  defp profile do
    case :inets.start(:httpc, profile: :actor_box_mcp) do
      {:ok, _pid} ->
        :ok

      {:error, {:already_started, _}} ->
        :ok
    end

    :actor_box_mcp
  end

  defp charlist_headers(headers),
    do: for({k, v} <- headers, do: {String.to_charlist(k), String.to_charlist(v)})

  defp ssl(url), do: [ssl: ActorBox.LLM.HTTP.ssl_opts(url)]
end
