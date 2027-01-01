defmodule ActorBox.ConversationEventsHTTPTest do
  # test/fixtures/conversation_events_http.json is the Python server answering
  # the event routes and the event sockets for a store of conversations with
  # real SDK events on disk (scripts/fixtures/gen_conversation_events_http.py).
  # The store is laid down as Python left it, then each step is replayed in
  # order:
  #
  #   * an HTTP step must get the same status, content type and body;
  #   * a WebSocket step runs its operations against a Bandit listener: the
  #     first-frame auth, frames sent, HTTP requests made while subscribed,
  #     and `recv`, every frame until the server is quiet or closes, which
  #     must be Python's frames, text for text, and the same close code and
  #     reason. A connection Python refused before accepting it (invalid
  #     query parameters: FastAPI closes with 1008 before `accept`, which a
  #     real server sends as an HTTP 403) must be refused with 403.
  #
  # After every step the conversations directory must hold the files
  # Python's held. Times and UUIDs that are not in the store (a new event's)
  # are normalized to `{time}` and `{uuid}` on both sides; the store's own
  # must come back exactly.
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import Plug.Test

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Test.{TokenSigner, WsClient}

  @fixture_path "test/fixtures/conversation_events_http.json"
  @external_resource @fixture_path
  {:ok, fixture} = PyJSON.decode(File.read!(@fixture_path))
  @session_key Object.get(fixture, "session_key")
  @secret_key Object.get(fixture, "secret_key")
  @ids fixture |> Object.get("ids") |> Map.get(:pairs) |> Map.new()
  @scenarios Object.get(fixture, "scenarios")

  @time ~r/\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?/
  @uuid ~r/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/
  @fernet ~r/gAAAAA[A-Za-z0-9_\-]+=*/

  # Steps whose answer depends on the server's time zone (an aware or epoch
  # filter is compared in local time): the fixture was recorded in UTC.
  @zoned [
    "search, aware since (UTC offset)",
    "search, Z",
    "search, epoch number",
    "events, since, aware time"
  ]

  # How long a `recv` waits for the next frame before the server counts as
  # quiet (the generator waits a second; actor-box answers at once).
  @quiet_ms 300
  @first_frame_ms 5_000

  setup do
    previous = ActorBox.Config.current()
    previous_dir = System.get_env("OH_PERSISTENCE_DIR")

    on_exit(fn ->
      ActorBox.Config.put(previous)

      if previous_dir,
        do: System.put_env("OH_PERSISTENCE_DIR", previous_dir),
        else: System.delete_env("OH_PERSISTENCE_DIR")

      ActorBox.Conversations.Catalog.reset()
      ActorBox.Conversations.Loaded.reset()
    end)

    pid =
      start_supervised!(
        {Bandit, plug: ActorBox.Router, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    %{port: port}
  end

  for scenario <- @scenarios do
    @scenario scenario
    test "the Python server's events: #{Object.get(scenario, "name")}", %{port: port} do
      replay(@scenario, port)
    end
  end

  test "a writer's message that is not a Message, or not ported, is refused; nothing is logged",
       %{port: port} do
    [scenario | _] = @scenarios
    root = new_root()
    lay_down(root, Object.get(scenario, "store"), & &1)
    configure(root, PyJSON.object(session_key: true))
    main = String.replace(@ids["main"], "-", "")
    events = Path.join([root, "conversations", main, "events"])
    before = File.ls!(events)

    for {path, kind} <- [
          {"/sockets/session/#{main}", :session},
          {"/sockets/events/#{main}", :events}
        ],
        {message, code, detail} <- [
          # Python's own words (pydantic's str(ValidationError)).
          {~s({"role":"nobody","content":[]}), "ValidationError",
           "1 validation error for Message\nrole\n  Input should be 'user', 'system', 'assistant' or 'tool' [type=literal_error, input_value='nobody', input_type=str]\n    For further information visit https://errors.pydantic.dev/2.14/v/literal_error"},
          {~s([1]), "ValidationError",
           "1 validation error for Message\n  Input should be a valid dictionary or instance of Message [type=model_type, input_value=[1], input_type=list]\n    For further information visit https://errors.pydantic.dev/2.14/v/model_type"},
          {~s({"role":"user","content":[{"type":"image","image_urls":["https://x.test/a.png"]}]}),
           "NotImplementedError", "Not implemented in actor-box yet: image content"}
        ] do
      {101, socket} = WsClient.connect(port, path, [{"x-session-api-key", @session_key}])
      first = frames(socket, & &1, [])
      :ok = WsClient.send_text(socket, message)

      # On a slow machine the opening snapshot can come after the first
      # read gave up: then one leading snapshot is not part of the answer.
      [frame] =
        case {Enum.any?(first, &snapshot?/1), frames(socket, & &1, [])} do
          {false, [snapshot | rest]} -> if snapshot?(snapshot), do: rest, else: [snapshot | rest]
          {_, answer} -> answer
        end

      {:ok, error} = PyJSON.decode(Object.get(frame, "text"))

      case kind do
        :session -> assert Object.get(error, "type") == "error", inspect(error)
        :events -> assert Object.get(error, "kind") == "ServerErrorEvent", inspect(error)
      end

      assert Object.get(error, "code") == code, inspect(error)
      assert String.starts_with?(Object.get(error, "detail"), detail), inspect(error)
      :gen_tcp.close(socket)
    end

    assert File.ls!(events) == before
  end

  test "a conversation with a subscriber is not evicted for idleness", %{port: port} do
    [scenario | _] = @scenarios
    root = new_root()
    lay_down(root, Object.get(scenario, "store"), & &1)
    configure(root, PyJSON.object(session_key: true))
    config = ActorBox.Config.current()

    ActorBox.Config.put(%{
      config
      | extra: Map.put(config.extra, "conversation_idle_ttl_seconds", 1)
    })

    main = String.replace(@ids["main"], "-", "")
    dir = Path.join(root, "conversations")
    path = "/sockets/session/#{main}"
    {101, socket} = WsClient.connect(port, path, [{"x-session-api-key", @session_key}])
    [_sync, _snapshot] = frames(socket, & &1, [])
    Process.sleep(1100)
    ActorBox.Conversations.Loaded.sweep()
    assert ActorBox.Conversations.Loaded.loaded?(dir, main)

    :gen_tcp.close(socket)
    Process.sleep(100)
    ActorBox.Conversations.Loaded.sweep()
    refute ActorBox.Conversations.Loaded.loaded?(dir, main)
  end

  # Python and actor-box read one directory in turn: the fixture's store, a
  # state update actor-box logged, then one Python logged. Each answers the
  # same reads (search, count, get, batch, the session and events sockets'
  # replay, unreadable files included), which must agree once the
  # snapshot's own id and time are normalized. Runs when ACTOR_BOX_PYTHON
  # names the agent server's interpreter:
  #   ACTOR_BOX_PYTHON=$AGENT_SERVER/.venv/bin/python mix test --only python
  @tag :python
  test "live: Python and actor-box read each other's events", %{port: port} do
    python = System.fetch_env!("ACTOR_BOX_PYTHON")
    [scenario | _] = @scenarios
    root = new_root()
    lay_down(root, Object.get(scenario, "store"), & &1)
    signer = configure(root, PyJSON.object(session_key: true))
    ctx = %{root: root, signer: signer, port: port}

    main = String.replace(@ids["main"], "-", "")
    damaged = String.replace(@ids["damaged"], "-", "")
    m = "/api/conversations/#{main}/events"
    d = "/api/conversations/#{damaged}/events"

    reads = [
      %{method: "GET", path: m <> "/search"},
      %{method: "GET", path: m <> "/search?sort_order=TIMESTAMP_DESC&limit=5"},
      %{method: "GET", path: m <> "/search?kind=ConversationStateUpdateEvent"},
      %{method: "GET", path: m <> "/count"},
      %{method: "GET", path: d <> "/search"},
      %{method: "GET", path: m <> "/ee000000-0000-4000-8000-000000000010"},
      %{method: "GET", path: d <> "/ee000000-0000-4000-8000-000000000022"},
      %{method: "POST", path: m <> "/batch", body: ["ee000000-0000-4000-8000-000000000002", "x"]},
      %{ws: "/sockets/session/#{main}?after_seq=-1"},
      %{ws: "/sockets/events/#{main}?resend_mode=all"},
      %{ws: "/sockets/session/#{damaged}?after_seq=-1"}
    ]

    patch = fn by ->
      %{method: "PATCH", path: "/api/conversations/#{main}", body: %{tags: %{by: by}}}
    end

    [ours_patch] = run_ours([patch.("actor-box")], ctx)
    assert Object.get(ours_patch, "status") == 200
    ours1 = run_ours(reads, ctx)

    ActorBox.Conversations.Catalog.reset()
    ActorBox.Conversations.Loaded.reset()
    theirs = run_python(python, root, reads ++ [patch.("python")] ++ reads)
    {theirs1, [their_patch | theirs2]} = Enum.split(theirs, length(reads))
    assert Object.get(their_patch, "status") == 200

    ActorBox.Conversations.Catalog.reset()
    ActorBox.Conversations.Loaded.reset()
    ours2 = run_ours(reads, ctx)

    store = %Object{
      pairs:
        for {name, {text, mode}} <- tree(root, & &1) do
          {name, PyJSON.object(text: text, mode: mode)}
        end
    }

    known = known(store)
    norm = &normalize(&1, root, known)

    for {{ours, theirs}, step} <-
          Enum.zip(Enum.zip(ours1 ++ ours2, theirs1 ++ theirs2), reads ++ reads) do
      assert live_answer(ours, norm) == live_answer(theirs, norm),
             "#{inspect(step)}\n" <>
               diff(
                 PyJSON.encode!(live_answer(theirs, norm)),
                 PyJSON.encode!(live_answer(ours, norm))
               )
    end
  end

  defp run_ours(steps, ctx) do
    Enum.map(steps, fn
      %{ws: path} ->
        {101, socket} = WsClient.connect(ctx.port, path, headers("key", ctx))
        got = frames(socket, & &1, [])
        :gen_tcp.close(socket)
        Process.sleep(50)

        PyJSON.object(
          frames:
            Enum.map(got, fn frame ->
              if Object.has_key?(frame, "text"), do: Object.get(frame, "text"), else: frame
            end)
        )

      step ->
        step =
          PyJSON.object(
            [method: step.method, path: step.path] ++
              if(Map.has_key?(step, :body), do: [body: to_object(step.body)], else: [])
          )

        conn = request(step, ctx)
        PyJSON.object(status: conn.status, body: conn.resp_body)
    end)
  end

  defp to_object(%{} = map),
    do: %Object{pairs: Enum.map(map, fn {k, v} -> {to_string(k), to_object(v)} end)}

  defp to_object(list) when is_list(list), do: Enum.map(list, &to_object/1)
  defp to_object(value), do: value

  # An answer, normalized: an HTTP body as JSON, frames as their text.
  defp live_answer(answer, norm) do
    if Object.has_key?(answer, "frames") do
      Enum.map(Object.get(answer, "frames"), fn
        text when is_binary(text) -> norm.(text)
        close -> close
      end)
    else
      [Object.get(answer, "status"), answer(norm.(Object.get(answer, "body")))]
    end
  end

  defp run_python(python, root, steps) do
    input = Path.join(root, "steps.json")
    File.write!(input, JSON.encode!(steps))

    {out, 0} =
      System.cmd(
        "sh",
        [
          "-c",
          ~s("$0" -I "$1" "$2" "$3" "$4" 2>/dev/null),
          python,
          Path.expand("scripts/fixtures/check_conversation_events.py"),
          Path.join(root, "conversations"),
          input,
          @session_key
        ],
        cd: System.tmp_dir!(),
        env: [
          {"OPENHANDS_SUPPRESS_BANNER", "1"},
          {"OH_PERSISTENCE_DIR", Path.join(root, "persist")}
        ]
      )

    {:ok, answers} = out |> String.split("\n", trim: true) |> List.last() |> PyJSON.decode()
    answers
  end

  ## Replay

  defp replay(scenario, port) do
    config = Object.get(scenario, "config")
    root = new_root()
    store = Object.get(scenario, "store")
    known = known(store)
    norm = &normalize(&1, root, known)
    expected = lay_down(root, store, norm)
    signer = configure(root, config)
    ctx = %{root: root, signer: signer, norm: norm, port: port}
    utc = utc?()

    Enum.reduce(Object.get(scenario, "steps"), expected, fn step, expected ->
      name = Object.get(step, "name")

      cond do
        name in @zoned and not utc ->
          expected

        Object.has_key?(step, "ws") ->
          expected = run_ws(step, ctx, expected)
          expected = apply_changes(expected, Object.get(step, "changes"))
          check_tree(name, expected, ctx)

        true ->
          conn = request(step, ctx)
          check_answer(name, step, conn, ctx)
          expected = apply_changes(expected, Object.get(step, "changes"))
          check_tree(name, expected, ctx)
      end
    end)
  end

  defp check_answer(name, step, conn, ctx) do
    assert conn.status == Object.get(step, "status"),
           "#{name}: status #{conn.status} #{conn.resp_body}"

    if Object.has_key?(step, "content_type"),
      do: assert(content_type(conn) == Object.get(step, "content_type"), "#{name}: content type")

    want = Object.get(step, "response")
    got = answer(ctx.norm.(conn.resp_body))

    assert got == want,
           "#{name}: body differs\n#{diff(PyJSON.encode!(want), PyJSON.encode!(got))}"
  end

  defp apply_changes(expected, changes) do
    Enum.reduce(changes.pairs, expected, fn
      {file, nil}, acc ->
        Map.delete(acc, file)

      {file, entry}, acc ->
        Map.put(acc, file, {Object.get(entry, "text"), Object.get(entry, "mode")})
    end)
  end

  defp check_tree(name, expected, ctx) do
    actual = tree(ctx.root, ctx.norm)

    for file <- Enum.uniq(Map.keys(expected) ++ Map.keys(actual)) |> Enum.sort() do
      want = Map.get(expected, file)
      got = Map.get(actual, file)
      assert got == want, "#{name}: #{file} differs\n" <> diff(inspect(want), inspect(got))
    end

    expected
  end

  ## WebSockets

  defp run_ws(step, ctx, expected) do
    name = Object.get(step, "name")
    path = resolve(Object.get(step, "ws"), ctx.root)
    {status, socket} = WsClient.connect(ctx.port, path, headers(Object.get(step, "auth"), ctx))

    case Object.get(step, "refused") do
      nil ->
        assert status == 101, "#{name}: handshake #{status}"

        expected =
          step
          |> Object.get("ops")
          |> Enum.reduce(expected, fn op, expected -> run_op(name, op, socket, ctx, expected) end)

        :gen_tcp.close(socket)
        # Let the server see the close before the next step looks at the tree.
        Process.sleep(50)
        expected

      refused ->
        # Python's TestClient shows FastAPI's 1008 before accept; a server
        # refuses the handshake.
        assert Object.get(refused, "close") == 1008
        assert status == 403, "#{name}: handshake #{status}"
        :gen_tcp.close(socket)
        expected
    end
  end

  defp run_op(name, op, socket, ctx, expected) do
    case Object.get(op, "op") do
      "auth" ->
        frame =
          case Object.get(op, "as") do
            "key" ->
              PyJSON.object(type: "auth", session_api_key: Object.get(op, "key", @session_key))

            role ->
              PyJSON.object(type: "auth", token: token(role, ctx))
          end

        :ok = WsClient.send_text(socket, PyJSON.encode!(frame))
        expected

      "send" ->
        :ok = WsClient.send_text(socket, resolve(Object.get(op, "text"), ctx.root))
        expected

      "http" ->
        http = Object.get(op, "step")
        conn = request(http, ctx)

        check_answer(
          "#{name} / #{Object.get(http, "name")}",
          PyJSON.object(status: Object.get(op, "status"), response: Object.get(op, "response")),
          conn,
          ctx
        )

        expected = apply_changes(expected, Object.get(op, "changes"))
        check_tree("#{name} / #{Object.get(http, "name")}", expected, ctx)

      "recv" ->
        want = Object.get(op, "frames")
        got = frames(socket, ctx.norm, [], length(want))
        compare_frames(name, want, got)
        expected
    end
  end

  # The opening full_state snapshot, bare (events socket) or in the session
  # socket's transient envelope.
  defp snapshot?(frame) do
    with text when is_binary(text) <- Object.get(frame, "text"),
         {:ok, %Object{} = decoded} <- PyJSON.decode(text) do
      event =
        if Object.get(decoded, "type") == "transient",
          do: Object.get(decoded, "event"),
          else: decoded

      Object.get(event, "kind") == "ConversationStateUpdateEvent" and
        Object.get(event, "key") == "full_state"
    else
      _ -> false
    end
  end

  # Until the frames the recording has arrive (a loaded machine can take
  # more than the quiet window for the first), then any more until the
  # socket stays quiet.
  defp frames(socket, norm, acc, want \\ 0) do
    wait = if length(acc) < want, do: @first_frame_ms, else: @quiet_ms

    case WsClient.recv(socket, wait) do
      {:text, text} ->
        frames(socket, norm, [PyJSON.object(text: norm.(text)) | acc], want)

      {:close, code, reason} ->
        Enum.reverse([PyJSON.object(close: code, reason: reason) | acc])

      :timeout ->
        Enum.reverse(acc)

      :closed ->
        Enum.reverse([PyJSON.object(closed: true) | acc])
    end
  end

  defp compare_frames(name, want, got) do
    for {{w, g}, i} <- Enum.with_index(Enum.zip(want, got)) do
      assert g == w,
             "#{name}: frame #{i} differs\n#{diff(PyJSON.encode!(w), PyJSON.encode!(g))}"
    end

    assert length(got) == length(want),
           "#{name}: #{length(got)} frames, want #{length(want)}\n" <>
             inspect(Enum.map(got, &String.slice(PyJSON.encode!(&1), 0, 160)), pretty: true)
  end

  ## The store

  defp new_root do
    Path.join(
      System.tmp_dir!(),
      "actor-box-events-#{Base.encode32(:crypto.strong_rand_bytes(5), case: :lower)}"
    )
  end

  # The times and UUIDs the store holds (file names included): kept as
  # they are; any other is a new one.
  defp known(store) do
    text =
      Enum.map_join(store.pairs, "", fn {name, file} -> name <> Object.get(file, "text") end)

    %{
      times: MapSet.new(Regex.scan(@time, text) |> List.flatten()),
      uuids: MapSet.new(List.flatten(Regex.scan(@uuid, text)) ++ Map.values(@ids))
    }
  end

  defp lay_down(root, store, norm) do
    File.mkdir_p!(Path.join(root, "conversations"))

    for {name, file} <- store.pairs, into: %{} do
      path = Path.join([root, "conversations", name])
      File.mkdir_p!(Path.dirname(path))
      text = String.replace(Object.get(file, "text"), "{root}", root)
      File.write!(path, text)
      "0o" <> mode = Object.get(file, "mode")
      File.chmod!(path, String.to_integer(mode, 8))
      {norm.(name), {norm.(text), Object.get(file, "mode")}}
    end
  end

  defp tree(root, norm) do
    base = Path.join(root, "conversations")

    for path <- Path.wildcard(Path.join(base, "**"), match_dot: true),
        File.regular?(path),
        Path.basename(path) != "owner_lease.json",
        into: %{} do
      mode = File.stat!(path).mode |> Bitwise.band(0o777) |> Integer.to_string(8)
      {norm.(Path.relative_to(path, base)), {norm.(File.read!(path)), "0o" <> mode}}
    end
  end

  defp normalize(text, root, known) do
    text
    |> String.replace(root, "{root}")
    |> then(&Regex.replace(@time, &1, fn t -> if t in known.times, do: t, else: "{time}" end))
    |> then(&Regex.replace(@uuid, &1, fn id -> if id in known.uuids, do: id, else: "{uuid}" end))
    |> then(&Regex.replace(@fernet, &1, "{fernet}"))
  end

  defp configure(root, config) do
    signer = TokenSigner.new_key("qa-kid")
    jwt? = Object.get(config, "jwt") == true
    System.put_env("OH_PERSISTENCE_DIR", Path.join(root, "persist"))
    keys = if Object.get(config, "session_key", true) and not jwt?, do: [@session_key], else: []
    File.write!(root <> "-config.json", JSON.encode!(%{session_api_keys: keys}))

    env =
      %{"OH_CONVERSATIONS_PATH" => Path.join(root, "conversations")}
      |> Map.merge(
        if Object.get(config, "secret_key") || jwt?,
          do: %{"OH_SECRET_KEY" => @secret_key},
          else: %{}
      )
      |> Map.merge(
        if jwt?,
          do: %{
            "OH_AUTH_PUBLIC_KEYS_0_KID" => signer.kid,
            "OH_AUTH_PUBLIC_KEYS_0_PUBLIC_KEY" => signer.pem,
            "OH_AUTH_PUBLIC_KEYS_0_ISSUER" => "https://canvas.test",
            "OH_AUTH_PUBLIC_KEYS_0_AUDIENCE" => "agent-server"
          },
          else: %{}
      )

    ActorBox.Config.put(ActorBox.Config.load(env, root <> "-config.json"))
    ActorBox.Conversations.Catalog.reset()
    ActorBox.Conversations.Loaded.reset()
    signer
  end

  defp resolve(text, root) do
    Enum.reduce(@ids, String.replace(text, "{root}", root), fn {name, id}, acc ->
      acc
      |> String.replace("{dashed:#{name}}", id)
      |> String.replace("{#{name}}", String.replace(id, "-", ""))
    end)
  end

  defp token("write", ctx), do: TokenSigner.sign(ctx.signer)
  defp token("read", ctx), do: TokenSigner.sign(ctx.signer, %{"scope" => "api:read"})

  defp headers(auth, ctx) do
    case auth do
      "key" -> [{"x-session-api-key", @session_key}]
      "none" -> []
      role -> [{"authorization", "Bearer " <> token(role, ctx)}]
    end
  end

  defp request(step, ctx) do
    method = Object.get(step, "method", "GET") |> String.downcase() |> String.to_atom()
    path = resolve(Object.get(step, "path"), ctx.root)
    headers = headers(Object.get(step, "auth", "key"), ctx)

    {body, headers} =
      cond do
        Object.has_key?(step, "body") ->
          {resolve(PyJSON.encode!(Object.get(step, "body")), ctx.root),
           [{"content-type", "application/json"} | headers]}

        Object.has_key?(step, "raw") ->
          {Object.get(step, "raw"), [{"content-type", "application/json"} | headers]}

        true ->
          {nil, headers}
      end

    headers
    |> Enum.reduce(conn(method, path, body), fn {k, v}, c -> Plug.Conn.put_req_header(c, k, v) end)
    |> ActorBox.Router.call([])
  end

  defp utc? do
    :calendar.universal_time_to_local_time({{2026, 1, 2}, {10, 0, 0}}) ==
      {{2026, 1, 2}, {10, 0, 0}}
  end

  defp content_type(conn) do
    case Plug.Conn.get_resp_header(conn, "content-type") do
      [value] -> value
      [] -> nil
    end
  end

  defp answer(text) do
    case PyJSON.decode(text) do
      {:ok, value} ->
        value =
          if match?(%Object{}, value) and Object.has_key?(value, "error_id"),
            do: Object.put(value, "error_id", "<error_id>"),
            else: value

        PyJSON.object(json: value)

      {:error, _} ->
        PyJSON.object(text: text)
    end
  end

  defp diff(expected, actual) do
    prefix =
      Enum.zip(String.graphemes(expected), String.graphemes(actual))
      |> Enum.take_while(fn {a, b} -> a == b end)
      |> length()

    from = max(prefix - 200, 0)

    "expected: ..." <>
      String.slice(expected, from, 400) <> "\n  actual: ..." <> String.slice(actual, from, 400)
  end
end
