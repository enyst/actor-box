defmodule ActorBox.AgentRunHTTPTest do
  # test/fixtures/agent_run_http.json is the Python server running agent
  # turns against a scripted fake LLM (scripts/fixtures/gen_agent_run_http.py).
  # Each scenario is replayed here against the same script served by
  # ActorBox.Test.FakeLLM: every step must get the same status, content type
  # and body, every socket the same frames, every step the same file changes
  # (text and mode), and the fake LLM the same requests (path, headers,
  # body text), all normalized as the recorder normalizes them (`norm/2`:
  # root, LLM URL, UUIDs and 32-hex ids numbered by first appearance, times,
  # latencies and cost timestamps). Numbering by first appearance makes the
  # ids line up: an event id and every `parent_id`, `leaf_event_id` and
  # `last_user_message_id` naming it read the same on both sides.
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import Plug.Test

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Test.{FakeLLM, TokenSigner, WsClient}

  @gate_socket "/tmp/actor-box-qa-gate.sock"
  @fixture_path "test/fixtures/agent_run_http.json"
  @external_resource @fixture_path
  {:ok, fixture} = PyJSON.decode(File.read!(@fixture_path))
  @session_key Object.get(fixture, "session_key")

  # The recorder's test-only key (AUTH_JWK): a step's `token` claims are
  # signed with it here, as there.
  @auth_key fixture
            |> Object.get("auth_key")
            |> Object.get("jwk")
            |> TokenSigner.from_jwk("qa-run")
  @ids fixture |> Object.get("ids") |> Map.get(:pairs) |> Map.new()
  @scenarios Object.get(fixture, "scenarios")
  @project_ids fixture |> Object.get("project_ids") |> List.wrap()
  @unknown "ffffffff-ffff-ffff-ffff-ffffffffffff"
  @fixed [@unknown | Map.values(@ids)]
  # The repr of LiteLLM's ModelResponse in an LLMNoResponseError's detail.
  @no_response ~r/((?:or reasoning|is less than 1)\. Response: )[^"\\]*/
  @fixed_hex Enum.map(@fixed, &String.replace(&1, "-", ""))

  @time ~r/\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(?::\d{2}(?:\.\d{1,6})?)?/
  # find_conversations' "last active YYYY-MM-DD HH:MM UTC".
  @last_active ~r/last active \d{4}-\d{2}-\d{2} \d{2}:\d{2} UTC/
  @uuid ~r/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/
  @hex32 ~r/(?<![0-9a-f])[0-9a-f]{32}(?![0-9a-f])/
  @latency ~r/"(latency|timestamp)": ?[0-9][0-9.e\-]*/
  @hostname ~r/("hostname": ?")[^"\\]*(")/
  @username ~r/("username": ?")[^"\\]*(")/
  # The recorder's ROOT and LOCK: every scenario runs in the same fixed
  # directory on both sides (not under TMPDIR), so outputs, where a long one
  # is cut and saved outputs' hash names are the same on every machine; the
  # flock on the file beside it keeps runs on one machine apart.
  @root "/tmp/actor-box-qa-run"
  @lock "/tmp/actor-box-qa-run.lock"
  # The recorder's DEFAULT_MODE: a file created with the default mode (0o666
  # less the umask; the recorder's is 022, this process's may differ).
  @default_mode "{0o666-umask}"
  @quiet_ms 1000
  @marker ~r{(?:^|/)events/\.eventlog-len-(\d+)\.marker$}
  @event_file ~r{(?:^|/)events/event-\d+-[^/]+\.json$}

  setup do
    previous = ActorBox.Config.current()
    previous_dir = System.get_env("OH_PERSISTENCE_DIR")
    previous_chromium = Application.fetch_env(:actor_box, :chromium)
    previous_terminal = Application.fetch_env(:actor_box, :terminal_executor)

    on_exit(fn ->
      ActorBox.Config.put(previous)

      if previous_dir,
        do: System.put_env("OH_PERSISTENCE_DIR", previous_dir),
        else: System.delete_env("OH_PERSISTENCE_DIR")

      case previous_chromium do
        {:ok, value} -> Application.put_env(:actor_box, :chromium, value)
        :error -> Application.delete_env(:actor_box, :chromium)
      end

      case previous_terminal do
        {:ok, value} -> Application.put_env(:actor_box, :terminal_executor, value)
        :error -> Application.delete_env(:actor_box, :terminal_executor)
      end

      Application.delete_env(:actor_box, :project_ids)
      Application.delete_env(:actor_box, :comment_ids)
      Application.delete_env(:actor_box, :coordinator_ids)
      Application.delete_env(:actor_box, :child_ids)
      Application.delete_env(:actor_box, :project_profile_ids)
      ActorBox.Conversations.Catalog.reset()
      ActorBox.Conversations.Loaded.reset()
      ActorBox.Tools.Terminal.Sessions.close_all()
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
    # The terminal runs in tmux, as Python's does where it is installed: a
    # scenario whose model calls it needs tmux, unless its terminal has no
    # executor.
    if String.starts_with?(Object.get(scenario, "name"), "the terminal:") or
         (PyJSON.encode!(Object.get(scenario, "llm")) =~ ~s("name":"terminal") and
            Object.get(
              Object.get(scenario, "config") || PyJSON.object([]),
              "terminal_without_executor"
            ) !=
              true) do
      @tag :tmux
      @tag timeout: 300_000
    end

    test "the Python server's run: #{Object.get(scenario, "name")}", %{port: port} do
      replay(@scenario, port)
    end
  end

  # After a restart (the process's client tool kinds and the loaded
  # conversations forgotten), the first read by id reopens the
  # conversation and its stored client tools, as Python's does.
  test "a client action read by id after a restart", %{port: port} do
    scenario =
      Enum.find(@scenarios, &(Object.get(&1, "name") == "client tools dispatched to the client"))

    steps = Object.get(scenario, "steps")
    gets = Enum.find(steps, &(Object.get(&1, "op") == "event_gets"))

    again =
      gets
      |> Object.put("name", "each action by its saved id, first after a restart")
      |> Object.put("saved", true)
      |> Object.put("async", true)

    restart = PyJSON.object(op: "restart", name: "a restart", async: true)
    replay(Object.put(scenario, "steps", steps ++ [restart, again]), port)
  end

  # A blank title is refused before the worker starts (Python saves the
  # title after the launch, so its refusal leaves a worker running that a
  # retry would double); the detail is Python's str(ValidationError).
  test "a worker's blank title is refused before it starts", %{port: port} do
    scenario =
      Enum.find(
        @scenarios,
        &(Object.get(&1, "name") == "projects: the coordinator starts a worker")
      )

    steps = Object.get(scenario, "steps")
    {setup, _} = Enum.split_while(steps, &(Object.get(&1, "name") != "no task"))

    blank =
      PyJSON.object(
        op: "http",
        name: "a blank title",
        method: "POST",
        path: "/api/conversations/{coord}/children",
        body: PyJSON.object(task: "Draft.", title: " "),
        status: 422,
        content_type: "application/json",
        response:
          PyJSON.object(
            json:
              PyJSON.object(
                detail:
                  "1 validation error for UpdateConversationRequest\ntitle\n  Value error, title must not be blank [type=value_error, input_value=' ', input_type=str]\n    For further information visit https://errors.pydantic.dev/2.14/v/value_error"
              )
          )
      )

    # pydantic-core's excerpt of a long input counts UTF-8 bytes.
    accented =
      PyJSON.object(
        op: "http",
        name: "an accented title too long",
        method: "POST",
        path: "/api/conversations/{coord}/children",
        body: PyJSON.object(task: "Draft.", title: String.duplicate("Résumé ", 30)),
        status: 422,
        content_type: "application/json",
        response:
          PyJSON.object(
            json:
              PyJSON.object(
                detail:
                  "1 validation error for UpdateConversationRequest\ntitle\n  String should have at most 200 characters [type=string_too_long, input_value='Résumé Résumé Résum...umé Résumé Résumé ', input_type=str]\n    For further information visit https://errors.pydantic.dev/2.14/v/string_too_long"
              )
          )
      )

    # repr escapes what str.isprintable() rejects (U+202F here) before the
    # excerpt is cut.
    narrow =
      PyJSON.object(
        op: "http",
        name: "a title with a narrow no-break space",
        method: "POST",
        path: "/api/conversations/{coord}/children",
        body: PyJSON.object(task: "Draft.", title: String.duplicate("Bilan\u202f: été ", 22)),
        status: 422,
        content_type: "application/json",
        response:
          PyJSON.object(
            json:
              PyJSON.object(
                detail:
                  "1 validation error for UpdateConversationRequest\ntitle\n  String should have at most 200 characters [type=string_too_long, input_value='Bilan\\u202f: été Bilan...té Bilan\\u202f: été ', input_type=str]\n    For further information visit https://errors.pydantic.dev/2.14/v/string_too_long"
              )
          )
      )

    board =
      PyJSON.object(
        op: "http",
        name: "no worker on the board",
        method: "GET",
        path: "/api/projects/facade01000040008000000000000001/conversations",
        status: 200,
        content_type: "application/json",
        response:
          PyJSON.object(
            json:
              PyJSON.object(
                project_id: "{hex:1}",
                coordinator:
                  PyJSON.object(
                    conversation_id: "c00d0001000040008000000000000001",
                    title: "Alpha",
                    execution_status: "idle",
                    attention: "idle",
                    resolved: nil,
                    resolve_note: nil,
                    turn: nil,
                    ask: nil,
                    pull_requests: [],
                    summary: nil,
                    automation_id: nil,
                    parent_conversation_id: nil,
                    created_at: "{time}Z",
                    updated_at: "{time}Z"
                  ),
                conversations: []
              )
          )
      )

    scenario =
      scenario
      |> Object.put("steps", setup ++ [blank, accented, narrow, board])
      |> Object.put("llm_requests", [])
      |> Object.put("worker_requests", [])

    replay(scenario, port)
  end

  @tag :python
  @tag timeout: 1_200_000
  test "live: Python and actor-box run the same turns against the same fake model", %{
    port: port
  } do
    python = System.get_env("ACTOR_BOX_PYTHON") || flunk("set ACTOR_BOX_PYTHON")

    {out, 0} =
      System.cmd(
        "sh",
        [
          "-c",
          ~s("$0" -I "$1" 2>/dev/null),
          python,
          Path.expand("scripts/fixtures/gen_agent_run_http.py")
        ],
        cd: System.tmp_dir!(),
        env: [{"OPENHANDS_SUPPRESS_BANNER", "1"}]
      )

    {:ok, live} = PyJSON.decode(out)

    for scenario <- Object.get(live, "scenarios") do
      replay(scenario, port)
    end
  end

  ## Replay

  defp replay(scenario, port), do: with_root(&replay(scenario, port, &1))

  defp replay(scenario, port, root) do
    File.mkdir_p!(Path.join(root, "conversations"))
    setup_files(root, Object.get(scenario, "files"))
    setup_git(root, Object.get(scenario, "git") || [])
    # The script names workspace paths as `{root}/...`; the fake model's
    # own URL is not in it.
    {:ok, script} =
      PyJSON.decode(String.replace(PyJSON.encode!(Object.get(scenario, "llm")), "{root}", root))

    {:ok, title_script} =
      PyJSON.decode(
        String.replace(PyJSON.encode!(Object.get(scenario, "title_llm") || []), "{root}", root)
      )

    {:ok, worker_script} =
      PyJSON.decode(
        String.replace(PyJSON.encode!(Object.get(scenario, "worker_llm") || []), "{root}", root)
      )

    fake = FakeLLM.start(script, title_script, worker_script)
    config = Object.get(scenario, "config")

    # The recorder's FakeGate, on the same socket path, and the server's
    # OH_EGRESS_SOCKET.
    fake =
      if Object.get(config, "gate") == true,
        do: FakeLLM.start_gate(fake, @gate_socket, Object.get(scenario, "gate_mint") || []),
        else: fake

    restore_env = pin_env(root)

    case Object.get(config, "egress_socket") do
      nil -> System.delete_env("OH_EGRESS_SOCKET")
      path -> System.put_env("OH_EGRESS_SOCKET", path)
    end

    configure(root, config)
    mcp_http = start_mcp_http(root, config)
    {:ok, counters} = Agent.start_link(fn -> %{uuids: %{}, hexes: %{}} end)
    ctx = %{root: root, llm: fake.url, fake: fake, counters: counters, port: port, sockets: %{}}

    try do
      {ctx, _before} =
        Enum.reduce(Object.get(scenario, "steps"), {ctx, files(root)}, fn step, {ctx, before} ->
          ctx = run_step(step, ctx)

          # A scenario recorded without files (the inbox's tag writes race
          # with its runs) compares none.
          if Object.get(step, "async") || Object.get(scenario, "no_files") do
            {ctx, before}
          else
            after_ = files(root)

            check_changes(
              Object.get(step, "name"),
              Object.get(step, "changes"),
              before,
              after_,
              ctx
            )

            {ctx, after_}
          end
        end)

      for task <- Map.get(ctx, :background, []), do: Task.await(task, 60_000)
      for {_, socket} <- ctx.sockets, do: :gen_tcp.close(socket)
      check_requests(Object.get(scenario, "llm_requests"), FakeLLM.requests(fake), ctx)

      if Object.has_key?(scenario, "title_requests"),
        do:
          check_requests(
            Object.get(scenario, "title_requests"),
            FakeLLM.title_requests(fake),
            ctx
          )

      if Object.has_key?(scenario, "worker_requests"),
        do:
          check_requests(
            Object.get(scenario, "worker_requests"),
            FakeLLM.worker_requests(fake),
            ctx
          )

      if mcp_http,
        do: check_mcp_http(Object.get(scenario, "mcp_http_log"), root, ctx)
    after
      if mcp_http, do: stop_mcp_http(mcp_http)
      FakeLLM.stop(fake)
      System.delete_env("OH_EGRESS_SOCKET")
      restore_env.()
    end
  end

  # The recorder's pinned_env: an empty executable `{root}/bin/python` first
  # on PATH (the interpreter the terminal's prompt reports, part of the text
  # a long output is cut from), HOME an empty `{root}/home`, a C.UTF-8
  # locale, no TMUX or CDPATH. The server's terminals inherit it.
  defp pin_env(root) do
    saved = System.get_env()
    python = Path.join([root, "bin", "python"])
    File.mkdir_p!(Path.dirname(python))
    File.write!(python, "")
    File.chmod!(python, 0o755)
    File.mkdir_p!(Path.join(root, "home"))

    System.put_env(%{
      "PATH" => Path.dirname(python) <> ":" <> System.get_env("PATH", ""),
      "HOME" => Path.join(root, "home"),
      "LANG" => "C.UTF-8",
      "LC_ALL" => "C.UTF-8"
    })

    System.delete_env("TMUX")
    System.delete_env("CDPATH")

    fn ->
      for {k, _} <- System.get_env(), not Map.has_key?(saved, k), do: System.delete_env(k)
      System.put_env(saved)
    end
  end

  defp http_step(step, ctx) do
    name = Object.get(step, "name")
    {micros, conn} = :timer.tc(fn -> request(step, ctx) end)

    if Object.get(step, "quick"),
      do: assert(micros < 1_000_000, "#{name}: took #{div(micros, 1000)} ms")

    assert conn.status == Object.get(step, "status"),
           "#{name}: status #{conn.status} #{conn.resp_body}"

    assert content_type(conn) == Object.get(step, "content_type"), "#{name}: content type"
    want = Object.get(step, "response")
    got = body_json(norm(conn.resp_body, ctx))

    assert got == want,
           "#{name}: body differs\n" <> diff(PyJSON.encode!(want), PyJSON.encode!(got))

    case Object.get(step, "response_headers") do
      nil ->
        :ok

      %Object{pairs: pairs} ->
        for {header, value} <- pairs do
          got =
            case Plug.Conn.get_resp_header(conn, header) do
              [v | _] -> v
              [] -> nil
            end

          assert got == value, "#{name}: header #{header}: #{inspect(got)}"
        end
    end

    ctx
  end

  defp run_step(step, ctx) do
    name = Object.get(step, "name")

    case Object.get(step, "op") do
      "http" ->
        if Object.get(step, "background") do
          # Sent while later steps run (the recorder's async request);
          # its answer is checked at the end of the scenario.
          task = Task.async(fn -> http_step(step, ctx) end)
          Map.update(ctx, :background, [task], &[task | &1])
        else
          ctx = http_step(step, ctx)

          # A quick step after a background one claims to overlap it, as
          # the recorder checks: the background answer must still wait.
          if Object.get(step, "quick") do
            for task <- Map.get(ctx, :background, []) do
              assert Task.yield(task, 0) == nil,
                     "#{name}: ran after the background step answered"
            end
          end

          ctx
        end

      # A quick step must not wait for a running step (the recorder's QUICK).
      "wait" ->
        # A socket frame sent just before may not have reached the server.
        Process.sleep(200)
        wait_run(resolve("{" <> Object.get(step, "conv") <> "}", ctx))
        ctx

      "wait_goal" ->
        Process.sleep(200)
        wait_goal(resolve("{" <> Object.get(step, "conv") <> "}", ctx))
        ctx

      "restart" ->
        ActorBox.Conversations.ClientTools.reset()
        ActorBox.Conversations.Loaded.shutdown()
        ctx

      "event_gets" ->
        # GET /events/{id} for each event of a kind, by the search's ids
        # (or, with "saved", by the ids the last such step read: a first
        # direct read).
        base = "/api/conversations/{" <> Object.get(step, "conv") <> "}/events"
        get = &request(PyJSON.object(method: "GET", path: &1), ctx)

        ids =
          if Object.get(step, "saved") do
            ctx.saved_ids
          else
            {:ok, page} = PyJSON.decode(get.(base <> "/search?limit=100").resp_body)

            for item <- Object.get(page, "items"),
                Object.get(item, "kind") == Object.get(step, "kind"),
                do: Object.get(item, "id")
          end

        got =
          for id <- ids do
            conn = get.(base <> "/" <> id)
            PyJSON.object(status: conn.status, response: body_json(norm(conn.resp_body, ctx)))
          end

        want = Object.get(step, "responses")

        assert got == want,
               "#{name}: responses differ\n" <> diff(PyJSON.encode!(want), PyJSON.encode!(got))

        Map.put(ctx, :saved_ids, ids)

      "tag_history" ->
        # Every `tags` state update, in order.
        path =
          "/api/conversations/{" <>
            Object.get(step, "conv") <>
            "}/events/search?limit=100&kind=ConversationStateUpdateEvent"

        {:ok, page} =
          PyJSON.decode(request(PyJSON.object(method: "GET", path: path), ctx).resp_body)

        got =
          for item <- Object.get(page, "items"),
              Object.get(item, "key") == "tags",
              do: Object.get(item, "value")

        want = Object.get(step, "tags")

        assert got == want,
               "#{name}: tags differ\n" <> diff(PyJSON.encode!(want), PyJSON.encode!(got))

        ctx

      "http_next_page" ->
        # The page after `path`'s, by the next_page_id a fresh GET gives.
        path = Object.get(step, "path")

        {:ok, first} =
          PyJSON.decode(request(PyJSON.object(method: "GET", path: path), ctx).resp_body)

        next = path <> "&page_id=" <> URI.encode_www_form(Object.get(first, "next_page_id"))
        step = Object.put(step, "path", next)
        http_step(Object.put(step, "method", "GET"), ctx)

      "wait_title" ->
        wait_title(resolve("{" <> Object.get(step, "conv") <> "}", ctx))
        ctx

      "release" ->
        FakeLLM.release(ctx.fake)
        Process.sleep(round((Object.get(step, "sleep") || 0.5) * 1000))
        await_markers(step, ctx)
        ctx

      "sleep" ->
        Process.sleep(round(Object.get(step, "seconds") * 1000))
        ctx

      "hold_lease" ->
        hex = @ids |> Map.fetch!(Object.get(step, "conv")) |> String.replace("-", "")
        lease = Path.join([ctx.root, "conversations", hex, "owner_lease.json"])

        if Object.get(step, "held", true),
          do:
            File.write!(
              lease,
              ~s({"owner_instance_id": "another-server", "generation": 7, "expires_at": 4102444800.0})
            ),
          else: File.rm(lease)

        ctx

      "llm_requests" ->
        count = Object.get(step, "count")
        deadline = System.monotonic_time(:millisecond) + 10_000

        Stream.repeatedly(fn -> length(FakeLLM.requests(ctx.fake)) end)
        |> Enum.find(fn n ->
          n >= count or
            (System.monotonic_time(:millisecond) > deadline and
               flunk("#{name}: never received (#{length(FakeLLM.requests(ctx.fake))} so far)")) or
            (Process.sleep(20) && false)
        end)

        ctx

      "ws_open" ->
        {101, socket} = WsClient.connect(ctx.port, resolve(Object.get(step, "path"), ctx))

        auth =
          case Object.get(step, "token") do
            nil -> %{type: "auth", session_api_key: @session_key}
            claims -> %{type: "auth", token: token(claims)}
          end

        :ok = WsClient.send_text(socket, JSON.encode!(auth))

        %{ctx | sockets: Map.put(ctx.sockets, Object.get(step, "socket"), socket)}

      "auth_log" ->
        log = Path.join([@root, "persist", "auth_log.jsonl"])

        lines =
          if File.exists?(log), do: String.split(File.read!(log), "\n", trim: true), else: []

        got =
          Enum.map(lines, fn line ->
            line
            |> String.replace(~r/^\{"time":"[^"]+"/, ~s({"time":"{time}"))
            |> norm(ctx)
            |> PyJSON.decode()
            |> elem(1)
          end)

        assert got == Object.get(step, "lines"),
               "#{name}: write log differs\n" <>
                 diff(PyJSON.encode!(Object.get(step, "lines")), PyJSON.encode!(got))

        ctx

      "ws_send" ->
        socket = Map.fetch!(ctx.sockets, Object.get(step, "socket"))
        :ok = WsClient.send_text(socket, resolve(Object.get(step, "text"), ctx))
        ctx

      "ws_recv" ->
        socket = Map.fetch!(ctx.sockets, Object.get(step, "socket"))
        got = frames(socket, ctx, [])
        want = Object.get(step, "frames")

        assert length(got) == length(want),
               "#{name}: #{length(got)} frames, expected #{length(want)}\n" <>
                 Enum.map_join(got, "\n", &String.slice(inspect(&1), 0, 300))

        for {w, g} <- Enum.zip(want, got) do
          assert g == w, "#{name}: frame differs\n" <> diff(PyJSON.encode!(w), PyJSON.encode!(g))
        end

        ctx

      "ws_close" ->
        {socket, sockets} = Map.pop(ctx.sockets, Object.get(step, "socket"))
        :gen_tcp.close(socket)
        %{ctx | sockets: sockets}
    end
  end

  defp frames(socket, ctx, acc) do
    case WsClient.recv(socket, @quiet_ms) do
      {:text, text} ->
        frames(socket, ctx, acc ++ [PyJSON.object(text: norm(text, ctx))])

      {:close, code, reason} ->
        acc ++ [PyJSON.object(close: code || 1000, reason: reason)]

      _ ->
        acc
    end
  end

  # Until the run is over: no run process and a status other than running,
  # read under the state lock.
  # Until the conversation has a title (the automatic one is saved in the
  # background).
  defp wait_title(hex, deadline \\ System.monotonic_time(:millisecond) + 60_000) do
    {dir, _cipher, _catalog} = ActorBox.Conversations.API.catalog()

    titled =
      case ActorBox.Conversations.Loaded.get(dir, hex) do
        nil -> false
        entry -> ActorBox.Settings.Model.get(entry.stored, "title") != nil
      end

    cond do
      titled ->
        Process.sleep(300)

      System.monotonic_time(:millisecond) > deadline ->
        flunk("#{hex} got no title")

      true ->
        Process.sleep(50)
        wait_title(hex, deadline)
    end
  end

  defp wait_goal(hex, deadline \\ System.monotonic_time(:millisecond) + 60_000) do
    {dir, _cipher, _catalog} = ActorBox.Conversations.API.catalog()

    cond do
      not ActorBox.Conversations.Goal.active?(Path.join(dir, hex)) ->
        wait_run(hex)

      System.monotonic_time(:millisecond) > deadline ->
        flunk("goal loop of #{hex} did not end")

      true ->
        Process.sleep(50)
        wait_goal(hex, deadline)
    end
  end

  defp wait_run(hex, deadline \\ System.monotonic_time(:millisecond) + 60_000) do
    {dir, _cipher, _catalog} = ActorBox.Conversations.API.catalog()
    conv_dir = Path.join(dir, hex)

    over =
      ActorBox.Conversations.Run.locked(conv_dir, fn ->
        status =
          case ActorBox.Conversations.Loaded.get(dir, hex) do
            nil -> "idle"
            entry -> ActorBox.Settings.Model.get(entry.state, "execution_status")
          end

        status != "running" and not ActorBox.Conversations.Run.running?(conv_dir)
      end)

    cond do
      over ->
        Process.sleep(300)

      System.monotonic_time(:millisecond) > deadline ->
        flunk("run of #{hex} did not end")

      true ->
        Process.sleep(50)
        wait_run(hex, deadline)
    end
  end

  defp check_changes(name, want, before, after_, ctx) do
    files = (Map.keys(before) ++ Map.keys(after_)) |> Enum.uniq() |> Enum.sort()

    got =
      files
      |> Enum.flat_map(fn file ->
        cond do
          not Map.has_key?(after_, file) ->
            [{norm(file, ctx), nil}]

          Map.get(before, file) != after_[file] ->
            entry = after_[file]

            entry =
              if Object.has_key?(entry, "text"),
                do: Object.put(entry, "text", norm(Object.get(entry, "text"), ctx)),
                else: entry

            [{norm(file, ctx), entry}]

          true ->
            []
        end
      end)
      # Sorted again once normalized, as the recorder does.
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {file, entry} -> {file, default_mode(entry, Object.get(want, file))} end)

    if Enum.map(got, &elem(&1, 0)) != Enum.map(want.pairs, &elem(&1, 0)) do
      # The changed events, to tell an ordering race from a real difference.
      for {f, e} <- got,
          String.contains?(f, "/event-"),
          do: IO.puts(:stderr, "changed #{f}: #{String.slice(inspect(e), 0, 400)}")
    end

    assert Enum.map(got, &elem(&1, 0)) == Enum.map(want.pairs, &elem(&1, 0)),
           "#{name}: changed files differ\n" <>
             "expected: #{inspect(Enum.map(want.pairs, &elem(&1, 0)))}\n" <>
             "  actual: #{inspect(Enum.map(got, &elem(&1, 0)))}"

    for {{file, w}, {_, g}} <- Enum.zip(want.pairs, got) do
      assert g == w,
             "#{name}: #{file} differs\n" <>
               diff(PyJSON.encode!(w), PyJSON.encode!(g))
    end
  end

  # The recorder's DEFAULT_MODE, where the recording has it: this process's
  # default mode reads as the marker.
  defp default_mode(nil, _want), do: nil

  defp default_mode(entry, want) do
    if want != nil and Object.get(want, "mode") == @default_mode and
         Object.get(entry, "mode") == own_default_mode(),
       do: Object.put(entry, "mode", @default_mode),
       else: entry
  end

  defp own_default_mode do
    case :persistent_term.get({__MODULE__, :default_mode}, nil) do
      nil ->
        probe = Path.join(System.tmp_dir!(), "qa-run-umask-#{System.unique_integer([:positive])}")
        File.write!(probe, "")
        {:ok, %File.Stat{mode: mode}} = File.stat(probe)
        File.rm!(probe)
        mode = "0o" <> Integer.to_string(Bitwise.band(mode, 0o777), 8)
        :persistent_term.put({__MODULE__, :default_mode}, mode)
        mode

      mode ->
        mode
    end
  end

  defp check_requests(want, got, ctx) do
    got =
      Enum.map(got, fn r ->
        headers = Enum.map(r.headers, fn {k, v} -> {k, norm(v, ctx)} end)
        body = norm(r.body, ctx)

        PyJSON.object(
          method: r.method,
          path: r.path,
          headers: %Object{pairs: headers},
          body: body
        )
      end)

    assert length(got) == length(want), "#{length(got)} LLM requests, expected #{length(want)}"

    for {{w, g}, i} <- Enum.with_index(Enum.zip(want, got)) do
      for key <- ~w(method path headers) do
        assert Object.get(g, key) == Object.get(w, key), "LLM request #{i}: #{key} differs"
      end

      assert Object.get(g, "body") == Object.get(w, "body"),
             "LLM request #{i}: body differs\n" <>
               diff(Object.get(w, "body"), Object.get(g, "body"))
    end
  end

  # The recorder's MCPHttp: the test MCP server serving HTTP on the
  # scenario's port, its requests logged; the POSTs it received compared
  # in order.
  defp start_mcp_http(root, config) do
    case Object.get(config, "mcp_http") do
      nil ->
        nil

      port_number ->
        env =
          [{~c"MCP_LOG", String.to_charlist(Path.join([root, "mcp", "http.log"]))}] ++
            case Object.get(config, "mcp_token") do
              nil -> [{~c"MCP_TOKEN", false}]
              token -> [{~c"MCP_TOKEN", String.to_charlist(token)}]
            end

        port =
          Port.open({:spawn_executable, System.find_executable("elixir")}, [
            :binary,
            :exit_status,
            {:line, 1024},
            args: [Path.join([root, "mcp", "server.exs"]), "--http", to_string(port_number)],
            env: env
          ])

        receive do
          {^port, {:data, {:eol, "listening"}}} -> port
        after
          30_000 -> flunk("the MCP test server did not start")
        end
    end
  end

  defp stop_mcp_http(port) do
    {:os_pid, pid} = Port.info(port, :os_pid)
    System.cmd("kill", ["-KILL", Integer.to_string(pid)], stderr_to_stdout: true)
    Port.close(port)
  rescue
    _ -> :ok
  end

  defp check_mcp_http(want, root, ctx) do
    got =
      for line <- String.split(File.read!(Path.join([root, "mcp", "http.log"])), "\n", trim: true),
          {:ok, entry} = PyJSON.decode(line),
          Object.get(entry, "method") == "POST" do
        {:ok, entry} = PyJSON.decode(norm(line, ctx))
        entry
      end

    assert length(got) == length(want),
           "#{length(got)} MCP requests, expected #{length(want)}:\n#{PyJSON.encode!(got)}"

    for {{w, g}, i} <- Enum.with_index(Enum.zip(want, got)),
        do:
          assert(
            PyJSON.encode!(g) == PyJSON.encode!(w),
            "MCP request #{i} differs\n" <> diff(PyJSON.encode!(w), PyJSON.encode!(g))
          )
  end

  ## Normalizing, as the recorder's Norm does

  defp norm(text, ctx) do
    text = Regex.replace(@no_response, text, "\\1{response}")
    text = text |> String.replace(ctx.root, "{root}") |> String.replace(ctx.llm, "{llm}")
    text = Regex.replace(~r/gAAAAA[A-Za-z0-9_\-]+=*/, text, "{fernet}")

    text =
      Regex.replace(@uuid, text, fn id ->
        if id in @fixed, do: id, else: "{uuid:#{number(ctx, :uuids, id)}}"
      end)

    text =
      Regex.replace(@hex32, text, fn hex ->
        if hex in @fixed_hex, do: hex, else: "{hex:#{number(ctx, :hexes, hex)}}"
      end)

    text = Regex.replace(@time, text, "{time}")
    text = Regex.replace(@last_active, text, "last active {time} UTC")
    text = Regex.replace(@hostname, text, "\\1{hostname}\\2")
    text = Regex.replace(@username, text, "\\1{username}\\2")

    text =
      Regex.replace(@latency, text, fn whole, name ->
        (whole |> String.split(":") |> hd()) <> ~s(: "{) <> name <> ~s(}")
      end)

    # A Condensation's forgotten ids are a set (Python writes them in hash
    # order): compared sorted, as the recorder writes them.
    Regex.replace(~r/("forgotten_event_ids":\s*\[)([^\]]*)(\])/, text, fn _, open, inner, close ->
      sep = if String.contains?(inner, ", "), do: ", ", else: ","

      items =
        if String.trim(inner) == "",
          do: [],
          else: inner |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.sort()

      open <> Enum.join(items, sep) <> close
    end)
  end

  defp number(ctx, kind, value) do
    Agent.get_and_update(ctx.counters, fn state ->
      seen = Map.fetch!(state, kind)

      case Map.fetch(seen, value) do
        {:ok, n} ->
          {n, state}

        :error ->
          {map_size(seen) + 1, Map.put(state, kind, Map.put(seen, value, map_size(seen) + 1))}
      end
    end)
  end

  defp body_json(text) do
    case PyJSON.decode(text) do
      {:ok, value} -> PyJSON.object(json: value)
      {:error, _} -> PyJSON.object(text: text)
    end
  end

  ## The server

  # `@root`, made empty for one scenario and removed after it, under the
  # flock the recorder holds for its whole run (util-linux `flock`, kept
  # running by the port until it is closed; where there is no `flock`, as on
  # macOS, runs are not kept apart).
  defp with_root(fun) do
    lock = lock_root()

    try do
      File.rm_rf!(@root)
      File.mkdir_p!(@root)
      fun.(@root)
    after
      # Background work a scenario left (a title call still retrying against
      # its stopped model) ends with it: the next scenario reuses the root
      # and the conversation ids, so a lingering title claim would keep its
      # conversation from being titled.
      for {_, pid} <- :ets.match_object(ActorBox.Conversations.Run, {{:title, :_}, :_}),
          is_pid(pid),
          do: Process.exit(pid, :kill)

      :ets.match_delete(ActorBox.Conversations.Run, {{:title, :_}, :_})
      File.rm_rf(@root)
      if lock, do: Port.close(lock)
    end
  end

  defp lock_root do
    if flock = System.find_executable("flock") do
      port =
        Port.open({:spawn_executable, flock}, [
          :binary,
          :exit_status,
          args: [@lock, "sh", "-c", "echo locked; exec cat >/dev/null"]
        ])

      receive do
        {^port, {:data, _}} -> port
        {^port, {:exit_status, status}} -> flunk("flock #{@lock} failed (#{status})")
      end
    end
  end

  # setup_git: a scenario's setup shell commands, run in the root with the
  # recorder's pinned git environment.
  @setup_git_env [
    {"GIT_CONFIG_NOSYSTEM", "1"},
    {"GIT_CONFIG_GLOBAL", "/dev/null"},
    {"GIT_AUTHOR_NAME", "Ada Tester"},
    {"GIT_AUTHOR_EMAIL", "ada@example.com"},
    {"GIT_COMMITTER_NAME", "Ada Tester"},
    {"GIT_COMMITTER_EMAIL", "ada@example.com"},
    {"GIT_AUTHOR_DATE", "2026-12-01T10:00:00+02:00"},
    {"GIT_COMMITTER_DATE", "2026-12-01T10:00:00+02:00"}
  ]

  defp setup_git(root, commands) do
    for command <- commands do
      {out, status} =
        System.cmd("sh", ["-c", String.replace(command, "{root}", root)],
          cd: root,
          env: @setup_git_env,
          stderr_to_stdout: true
        )

      if status != 0, do: flunk("setup `#{command}` failed: #{out}")
    end
  end

  # setup_files: a scenario's workspace files, written before the server
  # starts.
  defp setup_files(_root, nil), do: :ok

  defp setup_files(root, %Object{pairs: pairs}) do
    for {name, spec} <- pairs do
      path = String.replace(name, "{root}", root)
      File.mkdir_p!(Path.dirname(path))

      data =
        cond do
          Object.has_key?(spec, "text") -> Object.get(spec, "text")
          Object.has_key?(spec, "base64") -> Base.decode64!(Object.get(spec, "base64"))
          true -> String.duplicate(Object.get(spec, "repeat"), Object.get(spec, "times"))
        end

      File.write!(path, data)

      if mode = Object.get(spec, "mode"),
        do: File.chmod!(path, mode |> String.trim_leading("0o") |> String.to_integer(8))
    end
  end

  defp configure(root, config) do
    System.put_env("OH_PERSISTENCE_DIR", Path.join(root, "persist"))
    browser = Object.get(config, "enable_browser") == true

    File.write!(
      Path.join(root, "config.json"),
      JSON.encode!(
        %{
          secret_key: Object.get(config, "secret_key"),
          session_api_keys: [@session_key],
          enable_browser: browser,
          auth_public_keys:
            if(Object.get(config, "auth") == true,
              do: [TokenSigner.config_entry(@auth_key)],
              else: []
            )
        }
        |> Map.merge(
          case Object.get(config, "max_concurrent_runs") do
            nil -> %{}
            n -> %{max_concurrent_runs: n}
          end
        )
      )
    )

    # A Chromium is "found" so that enable_browser alone decides, as it did
    # where the recording was made.
    Application.put_env(:actor_box, :chromium, "/usr/bin/chromium")

    # The recorder's `terminal_without_executor`: a terminal that cannot run.
    Application.put_env(
      :actor_box,
      :terminal_executor,
      Object.get(config, "terminal_without_executor") != true
    )

    # The recorder fixes the projects router's uuid4: the same ids, in order.
    ids = Enum.map(@project_ids, &String.replace(&1, "-", ""))
    next = :counters.new(1, [])

    Application.put_env(:actor_box, :project_ids, fn ->
      :counters.add(next, 1, 1)
      Enum.at(ids, :counters.get(next, 1) - 1) || ActorBox.Wire.uuid_hex()
    end)

    # The recorder fixes the comments' uuid4 the same way: beef0001..., in order.
    comments = :counters.new(1, [])

    Application.put_env(:actor_box, :comment_ids, fn ->
      :counters.add(comments, 1, 1)
      n = :counters.get(comments, 1) |> Integer.to_string() |> String.pad_leading(4, "0")
      "beef" <> n <> String.duplicate("0", 24)
    end)

    # A coordinator's id and a predefined project profile's, as the
    # recorder fixes them: the scenario's names, in order.
    for {key, field} <- [
          coordinator_ids: "coordinator_ids",
          project_profile_ids: "profile_ids",
          child_ids: "child_ids"
        ] do
      names = Object.get(config, field) || []
      taken = :counters.new(1, [])

      Application.put_env(:actor_box, key, fn ->
        :counters.add(taken, 1, 1)
        Map.fetch!(@ids, Enum.at(names, :counters.get(taken, 1) - 1))
      end)
    end

    env = %{
      "OH_CONVERSATIONS_PATH" => Path.join(root, "conversations"),
      "OH_WORKSPACE_PATH" => Path.join(root, "workspace"),
      "OH_CONVERSATION_WORKTREE_ROOT" => Path.join(root, "ws/worktrees")
    }

    ActorBox.Config.put(ActorBox.Config.load(env, Path.join(root, "config.json")))
    ActorBox.Conversations.Catalog.reset()
    ActorBox.Conversations.Loaded.reset()
  end

  # The conversations directory, once no event append is half done (up to
  # 3 s), as the recorder's `files` waits: each events directory has one
  # length marker naming its event count (none when it has no events).
  # The event logs a step's recording reached (their length markers): the
  # replay waits for them (up to 10 s) before comparing, so a slower answer
  # is not read as a difference.
  defp await_markers(step, ctx) do
    deadline = System.monotonic_time(:millisecond) + 10_000

    # A marker the step removed (a shorter log's) is not waited for.
    for {name, entry} <- (Object.get(step, "changes") || %Object{}).pairs,
        entry != nil,
        Regex.match?(@marker, name) do
      await_file(Path.join([ctx.root, "conversations", name]), deadline)
    end
  end

  defp await_file(path, deadline) do
    unless File.exists?(path) or System.monotonic_time(:millisecond) > deadline do
      Process.sleep(50)
      await_file(path, deadline)
    end
  end

  defp files(root, deadline \\ System.monotonic_time(:millisecond) + 3000) do
    snapshot = snapshot(root)

    if settled?(snapshot) or System.monotonic_time(:millisecond) > deadline do
      snapshot
    else
      Process.sleep(50)
      files(root, deadline)
    end
  end

  defp settled?(snapshot) do
    {counts, markers} =
      Enum.reduce(Map.keys(snapshot), {%{}, %{}}, fn name, {counts, markers} ->
        cond do
          m = Regex.run(@marker, name, return: :index) ->
            [{start, _}, {ns, nl}] = m
            n = String.to_integer(binary_part(name, ns, nl))
            {counts, Map.update(markers, binary_part(name, 0, start), [n], &[n | &1])}

          m = Regex.run(@event_file, name, return: :index) ->
            [{start, _}] = m
            {Map.update(counts, binary_part(name, 0, start), 1, &(&1 + 1)), markers}

          true ->
            {counts, markers}
        end
      end)

    (Map.keys(counts) ++ Map.keys(markers))
    |> Enum.uniq()
    |> Enum.all?(fn prefix ->
      n = Map.get(counts, prefix, 0)
      Map.get(markers, prefix, []) == if(n > 0, do: [n], else: [])
    end)
  end

  @big 1024 * 1024

  # The conversations directory (names relative to it) and the workspaces
  # under `ws/` (names absolute, the `.git` the server makes left out): a
  # file is its text when it is UTF-8, else its bytes in base64; one over
  # 1 MiB is its size and SHA-256.
  defp snapshot(root) do
    base = Path.join(root, "conversations")
    workspaces = Path.join(root, "ws")

    for {dir, relative} <- [{base, true}, {workspaces, false}],
        path <- Path.wildcard(Path.join(dir, "**"), match_dot: true),
        Path.basename(path) != "owner_lease.json",
        ".git" not in Path.split(Path.relative_to(path, dir)),
        {:ok, %File.Stat{type: :regular, mode: mode}} <- [File.lstat(path)],
        {:ok, data} <- [File.read(path)],
        into: %{} do
      mode = "0o" <> Integer.to_string(Bitwise.band(mode, 0o777), 8)

      entry =
        cond do
          byte_size(data) > @big ->
            hash = :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
            PyJSON.object(size: byte_size(data), sha256: hash, mode: mode)

          String.valid?(data) ->
            PyJSON.object(text: data, mode: mode)

          true ->
            PyJSON.object(base64: Base.encode64(data), mode: mode)
        end

      {if(relative, do: Path.relative_to(path, base), else: path), entry}
    end
  end

  defp resolve(text, ctx) do
    text = text |> String.replace("{root}", ctx.root) |> String.replace("{llm}", ctx.llm)
    text = Regex.replace(~r/\{ask:(\w+)\}/, text, fn _, name -> latest_ask(ctx, name) end)

    Enum.reduce(@ids, text, fn {name, id}, acc ->
      acc
      |> String.replace("{dashed:#{name}}", id)
      |> String.replace("{#{name}}", String.replace(id, "-", ""))
    end)
  end

  # The id of the latest `ask_user` call saved in conversation `name`.
  defp latest_ask(ctx, name) do
    hex = @ids |> Map.fetch!(name) |> String.replace("-", "")

    Path.join([ctx.root, "conversations", hex, "events", "event-*.json"])
    |> Path.wildcard()
    |> Enum.sort()
    |> Enum.map(fn path ->
      {:ok, event} = PyJSON.decode(File.read!(path))
      event
    end)
    |> Enum.filter(
      &(Object.get(&1, "kind") == "ActionEvent" and Object.get(&1, "tool_name") == "ask_user")
    )
    |> List.last(%Object{})
    |> Object.get("id")
    |> Kernel.||("")
  end

  defp request(step, ctx) do
    method = Object.get(step, "method") |> String.downcase() |> String.to_atom()
    path = resolve(Object.get(step, "path"), ctx)

    {body, headers} =
      cond do
        Object.has_key?(step, "body") ->
          {resolve(PyJSON.encode!(Object.get(step, "body")), ctx),
           [{"content-type", "application/json"}]}

        Object.has_key?(step, "multipart") ->
          multipart(Object.get(step, "multipart"))

        true ->
          {nil, []}
      end

    credential =
      case Object.get(step, "token") do
        nil -> [{"x-session-api-key", @session_key}]
        claims -> [{"authorization", "Bearer " <> token(claims)}]
      end

    extra =
      case Object.get(step, "headers") do
        nil ->
          []

        %Object{pairs: pairs} ->
          Enum.map(pairs, fn {k, v} -> {String.downcase(k), resolve(v, ctx)} end)
      end

    (credential ++ headers ++ extra)
    |> Enum.reduce(conn(method, path, body), fn {k, v}, c -> Plug.Conn.put_req_header(c, k, v) end)
    |> ActorBox.Router.call([])
  end

  defp token(%Object{pairs: pairs}), do: TokenSigner.sign(@auth_key, Map.new(pairs))

  # The recorder's form: text fields, then files, as httpx sends them.
  @boundary "actor-box-replay-boundary"
  defp multipart(form) do
    fields = for {k, v} <- (Object.get(form, "fields") || %Object{}).pairs, do: {k, nil, v}

    files =
      for {k, [filename, text]} <- (Object.get(form, "files") || %Object{}).pairs,
          do: {k, filename, text}

    body =
      Enum.map_join(fields ++ files, fn {k, filename, v} ->
        disposition =
          if filename,
            do:
              ~s(form-data; name="#{k}"; filename="#{filename}"\r\nContent-Type: application/octet-stream),
            else: ~s(form-data; name="#{k}")

        "--#{@boundary}\r\nContent-Disposition: #{disposition}\r\n\r\n#{v}\r\n"
      end) <> "--#{@boundary}--\r\n"

    {body, [{"content-type", "multipart/form-data; boundary=#{@boundary}"}]}
  end

  defp content_type(conn) do
    case Plug.Conn.get_resp_header(conn, "content-type") do
      [value] -> value
      [] -> nil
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
