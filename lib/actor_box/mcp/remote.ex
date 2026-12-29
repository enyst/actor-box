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
    do: if(String.starts_with?(url, "http"), do: {:ok, :http}, else: invalid(url))

  defp kind("sse", url),
    do: if(String.starts_with?(url, "http"), do: {:ok, :sse}, else: invalid(url))

  defp kind(_, url) do
    cond do
      not String.starts_with?(url, "http") -> invalid(url)
      Regex.match?(~r{/sse(/|\?|&|$)}, URI.parse(url).path || "") -> {:ok, :sse}
      true -> {:ok, :http}
    end
  end

  defp invalid(url), do: {:error, "Invalid URL: #{url}"}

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
  body or an event stream), `{:status, status}` for an answer that is not
  2xx, `{:failed, reason}` when no answer came, and `:done` last.
  """
  def post(client, url, headers, body, tag) do
    spawn(fn ->
      ref = Process.monitor(client)
      result = request(:post, url, headers, body)
      deliver(result, client, tag, ref)
      send(client, {:mcp_http, tag, :done})
    end)

    :ok
  end

  @doc """
  GET the event stream at `url` from a process of its own, reporting
  `{:status, status}` (not 2xx), `{:failed, reason}`, `{:event, name,
  data}` for each event (`message` when unnamed), then `:done` when the
  stream ends. The process ends with `client`.
  """
  def stream(client, url, headers, tag) do
    spawn(fn ->
      ref = Process.monitor(client)

      case open_stream(url, headers) do
        {:ok, conn, 200, rest, chunked} ->
          stream_loop(conn, client, tag, ref, chunked, rest, "")

        {:ok, conn, status, _rest, _chunked} ->
          close(conn)
          send(client, {:mcp_http, tag, {:status, status}})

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

  defp request(method, url, headers, body) do
    case start(method, url, headers, body) do
      {:ok, http} -> collect(http, nil, [])
      error -> error
    end
  end

  defp start(method, url, headers, body) do
    request =
      case method do
        :post -> {String.to_charlist(url), charlist_headers(headers), ~c"application/json", body}
        :get -> {String.to_charlist(url), charlist_headers(headers)}
      end

    case :httpc.request(
           method,
           request,
           [connect_timeout: 30_000, autoredirect: false] ++ ssl(url),
           [sync: false, stream: :self, body_format: :binary],
           profile()
         ) do
      {:ok, ref} -> {:ok, ref}
      {:error, reason} -> {:error, reason}
    end
  end

  # A whole answer: {:ok, status, headers, body} or {:error, reason}.
  defp collect(ref, headers, acc) do
    receive do
      {:http, {^ref, :stream_start, headers}} ->
        collect(ref, lower(headers), acc)

      {:http, {^ref, :stream, chunk}} ->
        collect(ref, headers, [acc, chunk])

      {:http, {^ref, :stream_end, _}} ->
        {:ok, 200, headers, IO.iodata_to_binary(acc)}

      {:http, {^ref, {{_, status, _}, headers, body}}} ->
        {:ok, status, lower(headers), body}

      {:http, {^ref, {:error, reason}}} ->
        {:error, reason}
    end
  end

  defp deliver({:ok, status, headers, body}, client, tag, _ref) do
    case get(headers, "mcp-session-id") do
      nil -> :ok
      id -> send(client, {:mcp_http, tag, {:session, id}})
    end

    cond do
      status not in 200..299 ->
        send(client, {:mcp_http, tag, {:status, status}})

      status == 202 or body == "" ->
        :ok

      String.starts_with?(
        String.downcase(get(headers, "content-type") || ""),
        "text/event-stream"
      ) ->
        {events, _} = events(body <> "\n\n")

        for {"message", data} <- events, data != "", do: message(client, tag, data)

      true ->
        message(client, tag, body)
    end
  end

  defp deliver({:error, reason}, client, tag, _ref),
    do: send(client, {:mcp_http, tag, {:failed, reason}})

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

  # A long-lived GET read as it arrives, on a socket of its own (`:httpc`
  # may hold a streamed body back): the status line and headers, then the
  # body, chunked or until the server closes it.
  defp open_stream(url, headers) do
    uri = URI.parse(url)
    target = (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")
    host = uri.host
    port = uri.port || if(uri.scheme == "https", do: 443, else: 80)

    lines =
      [
        "GET #{target} HTTP/1.1",
        "host: #{host}#{if uri.port, do: ":#{uri.port}", else: ""}",
        "cache-control: no-store"
      ] ++
        for({k, v} <- headers, do: "#{k}: #{v}") ++ ["", ""]

    with {:ok, conn} <- connect(uri.scheme, host, port),
         :ok <- conn_send(conn, Enum.join(lines, "\r\n")),
         {:ok, status, head, rest} <- read_head(conn, "") do
      chunked = String.contains?(String.downcase(get(head, "transfer-encoding") || ""), "chunked")
      {:ok, conn, status, rest, chunked}
    end
  end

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

        status =
          case String.split(status_line, " ", parts: 3) do
            [_, code | _] -> String.to_integer(code)
            _ -> 0
          end

        headers =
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

  # Polls the socket so that the client's end is noticed.
  defp stream_loop(conn, client, tag, ref, chunked, raw, buffer) do
    {data, raw, ended} = if chunked, do: dechunk(raw, ""), else: {raw, "", false}
    {events, buffer} = events(buffer <> data)
    for {name, d} <- events, do: send(client, {:mcp_http, tag, {:event, name, d}})

    if ended do
      close(conn)
    else
      receive do
        {:DOWN, ^ref, _, _, _} -> close(conn)
      after
        0 ->
          case conn_recv(conn, 200) do
            {:ok, more} -> stream_loop(conn, client, tag, ref, chunked, raw <> more, buffer)
            {:error, :timeout} -> stream_loop(conn, client, tag, ref, chunked, raw, buffer)
            {:error, _closed} -> close(conn)
          end
      end
    end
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

  defp lower(headers),
    do: Enum.map(headers, fn {k, v} -> {String.downcase(to_string(k)), to_string(v)} end)

  defp ssl(url), do: [ssl: ActorBox.LLM.HTTP.ssl_opts(url)]
end
