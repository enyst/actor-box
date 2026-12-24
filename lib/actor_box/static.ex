defmodule ActorBox.Static do
  @moduledoc """
  `static_files_path`, served at `/static` as the Python server mounts
  Starlette's `StaticFiles` there, and the `/` redirect that goes with it.

  The mount is decided once, at boot, as in Python: a configured path that
  is an existing directory. Without one, `/` stays the server info.

  Requests follow Starlette 1.3's `StaticFiles` and `FileResponse`: GET and
  HEAD only (405 otherwise), the path normalized and confined to the real
  directory (symlinks resolved, so a link out of it is 404), no directory
  listings (404), `ETag` and `Last-Modified` with 304 answers, and byte
  ranges (206, 400 and 416 with Starlette's texts).

  One difference: Python's ETag is an MD5 of the modification time (with
  its sub-second part) and the size. The BEAM reads modification times in
  whole seconds only, so that formula would keep the same ETag for a
  same-length rewrite within the same second. actor-box's ETag is the MD5
  of the file's bytes instead: same shape, changes with the content, never
  equal to Python's.
  """
  import Plug.Conn

  alias ActorBox.{Mime, PyJSON}

  @key {__MODULE__, :directory}

  @doc "Mount `config`'s `static_files_path` if it is an existing directory."
  def boot(config) do
    directory =
      case config.extra["static_files_path"] do
        path when is_binary(path) ->
          if File.dir?(path), do: realpath(Path.expand(path)), else: nil

        _ ->
          nil
      end

    :persistent_term.put(@key, directory)
  end

  @doc "The real path of the mounted directory, or nil."
  def directory, do: :persistent_term.get(@key, nil)

  @doc """
  `GET /` while mounted: a 302 to `/static/index.html`, or to `/static/`
  when there is no `index.html` (checked on each request).
  """
  def root_redirect(conn) do
    location =
      if File.exists?(Path.join(directory(), "index.html")),
        do: "/static/index.html",
        else: "/static/"

    conn
    |> put_resp_header("location", location)
    |> send_resp(302, "")
  end

  @doc """
  Serve `sub_path`, the route path after `/static` (it starts with "/").
  """
  def serve(conn, sub_path) do
    if conn.method in ["GET", "HEAD"] do
      case lookup(directory(), normalize(sub_path)) do
        {:file, full, stat} -> file_response(conn, full, stat)
        :not_found -> error(conn, 404, "Not Found")
        :forbidden -> error(conn, 401, "Unauthorized")
      end
    else
      error(conn, 405, "Method Not Allowed")
    end
  end

  defp error(conn, status, detail) do
    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(status, PyJSON.encode!(%{detail: detail}))
  end

  # `os.path.normpath(os.path.join(*route_path.split("/")))`: relative, with
  # "." and inner ".." removed; leading ".." stay (and fail the confinement).
  @doc false
  def normalize(route_path) do
    parts =
      route_path
      |> String.split("/")
      |> Enum.reject(&(&1 in ["", "."]))
      |> Enum.reduce([], fn
        "..", [last | rest] when last != ".." -> rest
        part, acc -> [part | acc]
      end)
      |> Enum.reverse()

    if parts == [], do: ".", else: Enum.join(parts, "/")
  end

  defp lookup(directory, path) do
    if String.contains?(path, <<0>>) do
      :not_found
    else
      full = realpath(Path.join(directory, path))

      if full == directory or String.starts_with?(full, slash(directory)) do
        stat(full)
      else
        :not_found
      end
    end
  end

  defp slash("/"), do: "/"
  defp slash(directory), do: directory <> "/"

  defp stat(full) do
    case File.stat(full, time: :posix) do
      {:ok, %File.Stat{type: :regular} = stat} -> {:file, full, stat}
      {:ok, _} -> :not_found
      {:error, :eacces} -> :forbidden
      {:error, _} -> :not_found
    end
  end

  @doc """
  `os.path.realpath` (not strict): symlinks resolved component by
  component; a missing component is kept as written.
  """
  def realpath(path), do: resolve(String.split(path, "/", trim: true), "/", 0)

  defp resolve([], resolved, _hops), do: resolved
  defp resolve(["." | rest], resolved, hops), do: resolve(rest, resolved, hops)
  defp resolve([".." | rest], resolved, hops), do: resolve(rest, Path.dirname(resolved), hops)

  defp resolve([part | rest], resolved, hops) do
    candidate = Path.join(resolved, part)

    with true <- hops < 40,
         {:ok, %File.Stat{type: :symlink}} <- File.lstat(candidate),
         {:ok, target} <- File.read_link(candidate) do
      base = if String.starts_with?(target, "/"), do: "/", else: resolved
      resolve(String.split(target, "/", trim: true) ++ rest, base, hops + 1)
    else
      _ -> resolve(rest, candidate, hops)
    end
  end

  # -- FileResponse ----------------------------------------------------------

  @doc """
  Send `full` (stat with posix times) as Starlette's `FileResponse` sends
  it: `content-type`, `accept-ranges`, `content-length`, `last-modified`,
  `etag`, byte ranges. Options: `:content_type` (default: guessed from the
  name), `:filename` (an attachment `content-disposition`, as Starlette
  quotes it) and `:conditional` (answer 304 to `If-None-Match` and
  `If-Modified-Since`, as `StaticFiles` does; default true).
  """
  def file_response(conn, full, stat, opts \\ []) do
    etag = etag(full)
    last_modified = http_date(stat.mtime)

    if Keyword.get(opts, :conditional, true) and not_modified?(conn, etag, last_modified) do
      conn |> put_resp_header("etag", etag) |> send_resp(304, "")
    else
      content_type = Keyword.get_lazy(opts, :content_type, fn -> content_type(full) end)

      conn =
        conn
        |> put_resp_header("content-type", content_type)
        |> put_resp_header("accept-ranges", "bytes")
        |> disposition(Keyword.get(opts, :filename))
        |> put_resp_header("content-length", Integer.to_string(stat.size))
        |> put_resp_header("last-modified", last_modified)
        |> put_resp_header("etag", etag)

      range = conn |> get_req_header("range") |> List.first()
      if_range = conn |> get_req_header("if-range") |> List.first()

      if range == nil or (if_range != nil and if_range not in [last_modified, etag]) do
        send_body(conn, 200, full, 0, stat.size)
      else
        ranged(conn, full, stat.size, content_type, range)
      end
    end
  end

  defp disposition(conn, nil), do: conn

  defp disposition(conn, filename) do
    quoted = URI.encode(filename, &(URI.char_unreserved?(&1) or &1 == ?/))

    value =
      if quoted == filename,
        do: ~s(attachment; filename="#{filename}"),
        else: "attachment; filename*=utf-8''" <> quoted

    put_resp_header(conn, "content-disposition", value)
  end

  defp content_type(full) do
    case Mime.guess(full) || "application/octet-stream" do
      "text/" <> _ = type -> type <> "; charset=utf-8"
      type -> type
    end
  end

  defp send_body(conn, status, full, offset, length) do
    conn = put_resp_header(conn, "content-length", Integer.to_string(length))

    if conn.method == "HEAD" or length == 0,
      do: send_resp(conn, status, ""),
      else: send_file(conn, status, full, offset, length)
  end

  defp ranged(conn, full, size, content_type, header) do
    case parse_range(header, size) do
      {:ok, [{first, last}]} ->
        conn
        |> put_resp_header("content-range", "bytes #{first}-#{last - 1}/#{size}")
        |> send_body(206, full, first, last - first)

      {:ok, ranges} ->
        multipart(conn, full, size, content_type, ranges)

      {:malformed, message} ->
        plain(conn, 400, message, [])

      :unsatisfiable ->
        plain(conn, 416, "", [{"content-range", "bytes */#{size}"}])
    end
  end

  # Starlette's PlainTextResponse, in place of the file's headers.
  defp plain(conn, status, body, headers) do
    conn =
      Enum.reduce(
        ~w(content-type accept-ranges content-disposition content-length last-modified etag),
        conn,
        &delete_resp_header(&2, &1)
      )

    headers
    |> Enum.reduce(conn, fn {k, v}, conn -> put_resp_header(conn, k, v) end)
    |> put_resp_header("content-type", "text/plain; charset=utf-8")
    |> send_resp(status, body)
  end

  defp multipart(conn, full, size, content_type, ranges) do
    boundary = Base.encode16(:crypto.strong_rand_bytes(13), case: :lower)

    parts =
      Enum.map(ranges, fn {first, last} ->
        head =
          "--#{boundary}\r\nContent-Type: #{content_type}\r\n" <>
            "Content-Range: bytes #{first}-#{last - 1}/#{size}\r\n\r\n"

        {head, first, last}
      end)

    length =
      Enum.reduce(parts, 4 + byte_size(boundary), fn {head, first, last}, acc ->
        acc + byte_size(head) + (last - first) + 2
      end)

    conn =
      conn
      |> put_resp_header("content-type", "multipart/byteranges; boundary=#{boundary}")
      |> put_resp_header("content-length", Integer.to_string(length))

    if conn.method == "HEAD" do
      send_resp(conn, 206, "")
    else
      {:ok, file} = :file.open(full, [:read, :binary, :raw])

      body =
        try do
          Enum.map(parts, fn {head, first, last} ->
            {:ok, data} = read_exactly(file, first, last - first)
            [head, data, "\r\n"]
          end)
        after
          :file.close(file)
        end

      send_resp(conn, 206, [body, "--#{boundary}--"])
    end
  end

  defp read_exactly(_file, _offset, 0), do: {:ok, ""}

  defp read_exactly(file, offset, length) do
    case :file.pread(file, offset, length) do
      {:ok, data} -> {:ok, data}
      :eof -> {:ok, ""}
    end
  end

  @doc """
  `FileResponse._parse_range_header`: `{:ok, ranges}` with end-exclusive
  ranges (merged when there are several), `{:malformed, text}` or
  `:unsatisfiable`.
  """
  def parse_range(header, size) do
    case String.split(header, "=", parts: 2) do
      [units, spec] ->
        if units |> String.trim() |> String.downcase() == "bytes" do
          check_ranges(parse_ranges(spec, size), size)
        else
          {:malformed, "Only support bytes range"}
        end

      [_] ->
        {:malformed, "Malformed range header."}
    end
  end

  defp check_ranges([], _size), do: {:malformed, "Range header: range must be requested"}

  defp check_ranges(ranges, size) do
    cond do
      Enum.any?(ranges, fn {first, _} -> not (first >= 0 and first < size) end) ->
        :unsatisfiable

      Enum.any?(ranges, fn {first, last} -> first > last end) ->
        {:malformed, "Range header: start must be less than end"}

      length(ranges) == 1 ->
        {:ok, ranges}

      true ->
        [head | tail] = Enum.sort(ranges)

        merged =
          Enum.reduce(tail, [head], fn {first, last}, [{prev_first, prev_last} | acc] = all ->
            if first <= prev_last,
              do: [{prev_first, max(prev_last, last)} | acc],
              else: [{first, last} | all]
          end)

        {:ok, Enum.reverse(merged)}
    end
  end

  defp parse_ranges(spec, size) do
    spec
    |> String.split(",")
    |> Enum.flat_map(fn part ->
      part = py_strip(part)

      with false <- part in ["", "-"],
           [first, last] <- String.split(part, "-", parts: 2),
           {:ok, range} <- range(py_strip(first), py_strip(last), size) do
        [range]
      else
        _ -> []
      end
    end)
  end

  defp range(first, last, size) do
    with {:ok, first_int} <- py_int(first, first == ""),
         {:ok, last_int} <- py_int(last, first != "" and last == "") do
      start = if first == "", do: max(size - last_int, 0), else: first_int

      finish =
        if first != "" and last != "" and last_int < size, do: last_int + 1, else: size

      {:ok, {start, finish}}
    end
  end

  # An empty side that Python never converts is fine; any other side must
  # be what `int()` accepts.
  defp py_int(_text, true), do: {:ok, 0}

  defp py_int(text, false) do
    case ActorBox.Lax.int(text) do
      {:ok, int} when is_integer(int) -> if int_literal?(text), do: {:ok, int}, else: :error
      _ -> :error
    end
  end

  # Lax.int also takes "1.0"; Python's int() does not.
  defp int_literal?(text), do: not String.contains?(text, ".")

  defp py_strip(text), do: String.trim(text)

  # -- Validators --------------------------------------------------------------

  # The MD5 of the bytes, read in chunks; see the moduledoc for why not
  # Python's time-and-size formula.
  @doc false
  def etag(full) do
    digest =
      full
      |> File.stream!(64 * 1024)
      |> Enum.reduce(:crypto.hash_init(:md5), &:crypto.hash_update(&2, &1))
      |> :crypto.hash_final()

    ~s(") <> Base.encode16(digest, case: :lower) <> ~s(")
  end

  defp http_date(posix) do
    posix
    |> DateTime.from_unix!()
    |> Calendar.strftime("%a, %d %b %Y %H:%M:%S GMT")
  end

  defp not_modified?(conn, etag, last_modified) do
    case conn |> get_req_header("if-none-match") |> List.first() do
      value when value not in [nil, ""] ->
        tags =
          value
          |> String.split(",")
          |> Enum.map(&(&1 |> String.trim() |> remove_weak()))

        etag in tags

      _ ->
        case conn |> get_req_header("if-modified-since") |> List.first() do
          nil ->
            false

          since ->
            with {:ok, since} <- parse_http_date(since),
                 {:ok, modified} <- parse_http_date(last_modified) do
              since >= modified
            else
              _ -> false
            end
        end
    end
  end

  defp remove_weak("W/" <> tag), do: tag
  defp remove_weak(tag), do: tag

  @months ~w(jan feb mar apr may jun jul aug sep oct nov dec)

  # The common forms `email.utils.parsedate` reads, as a comparable tuple
  # (the zone is ignored, as there): IMF-fixdate, RFC 850 and asctime.
  @doc false
  def parse_http_date(text) do
    words =
      text
      |> String.replace(",", " ")
      |> String.split()
      |> drop_weekday()
      |> split_dashed()

    case words do
      [day, month, year, time | _] when byte_size(month) >= 3 ->
        build_date(year, month, day, time)

      _ ->
        :error
    end
    |> case do
      :error -> asctime(words)
      ok -> ok
    end
  end

  defp drop_weekday([first | rest] = words) do
    if String.match?(first, ~r/^[a-z]+$/i) and
         String.downcase(String.slice(first, 0, 3)) in ~w(mon tue wed thu fri sat sun),
       do: rest,
       else: words
  end

  defp drop_weekday([]), do: []

  # RFC 850's "01-Dec-26" is three words.
  defp split_dashed([first | rest] = words) do
    case String.split(first, "-") do
      [day, month, year] -> [day, month, year | rest]
      _ -> words
    end
  end

  defp split_dashed([]), do: []

  defp asctime([month, day, time, year | _]), do: build_date(year, month, day, time)
  defp asctime(_), do: :error

  defp build_date(year, month, day, time) do
    with mon when is_integer(mon) <- month_number(month),
         {d, ""} <- Integer.parse(day),
         {y, ""} <- Integer.parse(year),
         [h, mi, s] <- time |> String.split(":") |> Enum.map(&Integer.parse/1) |> times() do
      y = if y < 100, do: if(y > 68, do: y + 1900, else: y + 2000), else: y
      {:ok, {y, mon, d, h, mi, s}}
    else
      _ -> :error
    end
  end

  defp times([{h, ""}, {mi, ""}, {s, ""}]), do: [h, mi, s]
  defp times([{h, ""}, {mi, ""}]), do: [h, mi, 0]
  defp times(_), do: :error

  defp month_number(month) do
    case Enum.find_index(@months, &(&1 == String.downcase(String.slice(month, 0, 3)))) do
      nil -> nil
      index -> index + 1
    end
  end
end
