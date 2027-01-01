defmodule ActorBox.ConversationsLifecycleHTTPTest do
  # test/fixtures/conversations_lifecycle_http.json is the Python server
  # creating, patching, archiving and deleting conversations
  # (scripts/fixtures/gen_conversations_lifecycle_http.py). Each step is sent
  # here in order and must get the same status, content type and body; and
  # after each step the conversations directory, normalized as the generator
  # normalizes it (times, event ids and Fernet tokens), must hold exactly the
  # files Python's held, with the same text and mode. `owner_lease.json` is
  # left out on both sides: Python keeps it while a conversation is loaded,
  # actor-box only while a write runs.
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import Plug.Test

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Test.TokenSigner

  @fixture_path "test/fixtures/conversations_lifecycle_http.json"
  @external_resource @fixture_path
  {:ok, fixture} = PyJSON.decode(File.read!(@fixture_path))
  @session_key Object.get(fixture, "session_key")
  @secret_key Object.get(fixture, "secret_key")
  @ids fixture |> Object.get("ids") |> Map.get(:pairs) |> Map.new()
  @scenarios Object.get(fixture, "scenarios")

  @time ~r/\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?/
  @uuid ~r/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/
  @fernet ~r/gAAAAA[A-Za-z0-9_\-]+=*/

  setup do
    previous = ActorBox.Config.current()
    previous_dir = System.get_env("OH_PERSISTENCE_DIR")

    on_exit(fn ->
      stop_titles()
      ActorBox.Config.put(previous)

      if previous_dir,
        do: System.put_env("OH_PERSISTENCE_DIR", previous_dir),
        else: System.delete_env("OH_PERSISTENCE_DIR")

      ActorBox.Conversations.Catalog.reset()
      ActorBox.Conversations.Loaded.reset()
      ActorBox.Conversations.ClientTools.reset()
    end)

    ActorBox.Conversations.ClientTools.reset()
    :ok
  end

  for scenario <- @scenarios do
    @scenario scenario
    test "the Python server's lifecycle: #{Object.get(scenario, "name")}" do
      replay(@scenario)
    end
  end

  test "a conversation whose agent cannot run here yet is not created" do
    root = start(PyJSON.object(session_key: true))

    body =
      create_body(root, "plain",
        initial_message:
          PyJSON.object(role: "user", content: [PyJSON.object(type: "text", text: "Hi")])
      )

    {501, answer} = send_json(:post, "/api/conversations", body)

    assert Object.get(answer, "detail") =~
             "Not implemented in actor-box yet: the model placeholder/model"

    assert File.ls!(Path.join(root, "conversations")) == []
  end

  test "ACP agents are not launched yet, nor ACP agent profiles" do
    root = start(PyJSON.object(session_key: true))

    acp =
      create_body(root, "plain",
        agent_settings: PyJSON.object(agent_kind: "acp", acp_server: "claude-code")
      )

    assert {501, _} = send_json(:post, "/api/conversations", acp)

    profile =
      root
      |> create_body("plain", [])
      |> Object.delete("agent_settings")
      |> Object.put("agent_profile_id", "ffffffff-ffff-4fff-bfff-ffffffffffff")

    assert {404, _} = send_json(:post, "/api/conversations", profile)

    acp_profile =
      PyJSON.object(
        schema_version: 4,
        agent_kind: "acp",
        id: "ffffffff-ffff-4fff-bfff-ffffffffffff",
        name: "qa-acp",
        acp_server: "codex"
      )

    dir = Path.join([root, "persist", "agent-profiles"])
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "qa-acp.json"), PyJSON.encode!(acp_profile))
    assert {501, _} = send_json(:post, "/api/conversations", profile)
    assert File.ls!(Path.join(root, "conversations")) == []
  end

  test "a coordinator whose first note cannot be delivered leaves no project" do
    root = start(PyJSON.object(session_key: true))
    persist = Path.join(root, "persist")
    File.mkdir_p!(Path.join(persist, "profiles"))
    File.mkdir_p!(Path.join(persist, "agent-profiles"))

    File.write!(
      Path.join([persist, "profiles", "qa-run.json"]),
      PyJSON.encode!(
        PyJSON.object(
          model: "openai/fake-model",
          api_key: "sk",
          base_url: "http://127.0.0.1:9/v1"
        )
      )
    )

    # A terminal with parameters launches, but the agent cannot get ready
    # here (actor-box answers 501 when the note is delivered).
    id = "ffffffff-ffff-4fff-bfff-ffffffffffff"

    File.write!(
      Path.join([persist, "agent-profiles", "qa-sub.json"]),
      PyJSON.encode!(
        PyJSON.object(
          schema_version: 4,
          id: id,
          name: "qa-sub",
          llm_profile_ref: "qa-run",
          tools: [
            PyJSON.object(name: "terminal", params: PyJSON.object(terminal_type: "subprocess"))
          ]
        )
      )
    )

    assert {200, _} =
             send_json(
               :patch,
               "/api/settings/experimental/projects",
               PyJSON.object(enabled: true)
             )

    assert {201, _} = send_json(:post, "/api/conversations", create_body(root, "plain", []))

    body =
      PyJSON.object(
        name: "Alpha",
        coordinator:
          PyJSON.object(
            agent_profile_id: id,
            title: "Alpha",
            source_conversation_id: @ids["plain"]
          )
      )

    assert {501, _} = send_json(:post, "/api/projects", body)
    assert {200, answer} = send_json(:get, "/api/projects", nil)
    assert Object.get(answer, "projects") == []
    assert File.ls!(Path.join(root, "workspace/projects")) == []
    # The coordinator it started is gone too: only the source is left.
    assert {200, found} = send_json(:get, "/api/conversations/search", nil)
    assert Enum.map(Object.get(found, "items"), &Object.get(&1, "id")) == [@ids["plain"]]
    assert File.ls!(Path.join(root, "conversations")) == [String.replace(@ids["plain"], "-", "")]
  end

  test "a profile with several LLM routes answers 501" do
    root = start(PyJSON.object(session_key: true))
    persist = Path.join(root, "persist")

    for name <- ~w(qa-a qa-b) do
      File.mkdir_p!(Path.join(persist, "profiles"))

      File.write!(
        Path.join([persist, "profiles", name <> ".json"]),
        PyJSON.encode!(PyJSON.object(model: "openai/gpt-4o", api_key: "sk", schema_version: 1))
      )
    end

    File.mkdir_p!(Path.join(persist, "agent-profiles"))
    id = "ffffffff-ffff-4fff-bfff-ffffffffffff"

    File.write!(
      Path.join([persist, "agent-profiles", "qa-router.json"]),
      PyJSON.encode!(
        PyJSON.object(
          schema_version: 4,
          id: id,
          name: "qa-router",
          llm_profile_ref: "qa-a",
          available_llm_profile_refs: ["qa-b"]
        )
      )
    )

    body =
      root
      |> create_body("plain", [])
      |> Object.delete("agent_settings")
      |> Object.put("agent_profile_id", id)

    {501, answer} = send_json(:post, "/api/conversations", body)
    assert Object.get(answer, "detail") =~ "RouterLLM"

    assert File.ls!(Path.join(root, "conversations")) == []
  end

  test "a fork without a body gets an id of its own" do
    root = start(PyJSON.object(session_key: true))
    {201, source} = send_json(:post, "/api/conversations", create_body(root, "plain", []))
    id = Object.get(source, "id")

    {201, fork} = send_json(:post, "/api/conversations/#{id}/fork", nil)
    assert Object.get(fork, "forked_from_conversation_id") == id
    assert Object.get(fork, "forked_from_event_id") == nil
    assert Object.get(fork, "execution_status") == "idle"
    assert Object.get(fork, "title") == nil
    refute Object.get(fork, "id") == id
    hex = String.replace(Object.get(fork, "id"), "-", "")
    assert File.exists?(Path.join([root, "conversations", hex, "meta.json"]))

    {200, again} = send_json(:get, "/api/conversations/#{Object.get(fork, "id")}", nil)
    assert Object.get(again, "forked_from_conversation_id") == id

    {422, bad} =
      send_json(
        :post,
        "/api/conversations/#{id}/fork",
        PyJSON.object(title: String.duplicate("t", 201))
      )

    assert [%Object{} = error] = Object.get(bad, "detail")
    assert Object.get(error, "loc") == ["body", "title"]

    # Only an absent or null body is the default request.
    count = length(File.ls!(Path.join(root, "conversations")))

    for body <- [false, 0, []] do
      {422, answer} = send_json(:post, "/api/conversations/#{id}/fork", body)

      assert Object.get(answer, "detail") == [
               PyJSON.object(
                 type: "model_attributes_type",
                 loc: ["body"],
                 msg: "Input should be a valid dictionary or object to extract fields from",
                 input: body
               )
             ]
    end

    # The tags go through ConversationTags' checks, as a create's do.
    refusals = [
      {PyJSON.object(Up: "v"),
       "Tag key 'Up' is invalid: keys must be lowercase alphanumeric only"},
      {PyJSON.object(k: String.duplicate("x", 257)),
       "Tag value for 'k' exceeds maximum length of 256 characters"}
    ]

    for {tags, message} <- refusals do
      {422, answer} = send_json(:post, "/api/conversations/#{id}/fork", PyJSON.object(tags: tags))

      assert Object.get(answer, "detail") == [
               PyJSON.object(
                 type: "value_error",
                 loc: ["body", "tags"],
                 msg: "Value error, " <> message,
                 input: tags,
                 ctx: PyJSON.object(error: message)
               )
             ]
    end

    # The length is in code points: 128 decomposed "é" are 256.
    decomposed = String.duplicate("e\u0301", 128)

    {422, answer} =
      send_json(
        :post,
        "/api/conversations/#{id}/fork",
        PyJSON.object(tags: PyJSON.object(k: decomposed <> "a"))
      )

    assert [%Object{} = error] = Object.get(answer, "detail")
    assert Object.get(error, "loc") == ["body", "tags"]
    assert length(File.ls!(Path.join(root, "conversations"))) == count

    {201, fork} =
      send_json(
        :post,
        "/api/conversations/#{id}/fork",
        PyJSON.object(tags: PyJSON.object(k: decomposed))
      )

    assert Object.get(Object.get(fork, "tags"), "k") == decomposed

    # null tags: the fork has none.
    {201, fork} = send_json(:post, "/api/conversations/#{id}/fork", PyJSON.object(tags: nil))
    assert Object.get(fork, "tags") == %Object{}
  end

  test "prompt and agent hooks answer 501" do
    root = start(PyJSON.object(session_key: true))

    hooks =
      PyJSON.object(
        stop: [
          PyJSON.object(
            hooks: [
              PyJSON.object(type: "prompt", prompt: "Done?"),
              PyJSON.object(type: "command", command: "true")
            ]
          )
        ]
      )

    body = root |> create_body("plain", []) |> Object.put("hook_config", hooks)
    {501, answer} = send_json(:post, "/api/conversations", body)
    assert Object.get(answer, "detail") == "Not implemented in actor-box yet: prompt hooks"
    assert File.ls!(Path.join(root, "conversations")) == []
  end

  test "a first message the run cannot drive leaves no worktree behind" do
    root = start(PyJSON.object(session_key: true))
    repo = Path.join(root, "ws/repo")
    File.mkdir_p!(repo)

    git = fn args ->
      {out, 0} = System.cmd("git", args, cd: repo, stderr_to_stdout: true)
      out
    end

    git.(~w(init -q -b main))
    git.(~w(-c user.email=qa@example.test -c user.name=qa commit -q --allow-empty -m init))

    image =
      PyJSON.object(
        role: "user",
        content: [PyJSON.object(type: "image", image_urls: ["data:image/png;base64,AAAA"])]
      )

    body =
      root
      |> create_body("plain", [worktree: true, initial_message: image], true)
      |> Object.put("workspace", PyJSON.object(working_dir: repo))

    {501, answer} = send_json(:post, "/api/conversations", body)
    assert Object.get(answer, "detail") =~ "image"
    assert File.ls!(Path.join(root, "conversations")) == []
    refute File.exists?(Path.join(root, "worktrees"))

    assert git.(~w(worktree list --porcelain))
           |> String.split("\n")
           |> Enum.count(&String.starts_with?(&1, "worktree ")) == 1

    assert git.(~w(branch --list openhands/*)) == ""
  end

  test "a launch while the agent-profile store is locked answers Busy (503)" do
    root = start(PyJSON.object(session_key: true))
    lock = Path.join([root, "persist", "agent-profiles", ".agent-profiles.lock"])
    File.mkdir_p!(Path.dirname(lock))
    Application.put_env(:actor_box, :file_lock_timeout_ms, 300)
    on_exit(fn -> Application.delete_env(:actor_box, :file_lock_timeout_ms) end)
    test = self()

    holder =
      spawn(fn ->
        ActorBox.FileLock.with_lock(lock, fn ->
          send(test, :held)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :held, 5_000

    body =
      root
      |> create_body("plain", [])
      |> Object.delete("agent_settings")
      |> Object.put("agent_profile_id", "ffffffff-ffff-4fff-bfff-ffffffffffff")

    assert {503, answer} = send_json(:post, "/api/conversations", body)

    assert answer ==
             PyJSON.object(
               detail: "Internal Server Error",
               exception: "503: Agent profile store is busy"
             )

    send(holder, :release)
  end

  test "a lease another live server holds keeps the conversation from this one" do
    root = start(PyJSON.object(session_key: true))
    assert {201, _} = send_json(:post, "/api/conversations", create_body(root, "plain", []))
    hex = String.replace(@ids["plain"], "-", "")
    dir = Path.join([root, "conversations", hex])
    # Ours while it is loaded.
    assert File.exists?(Path.join(dir, "owner_lease.json"))

    # Another server on this host, alive (our own OS process), lease unexpired.
    {:ok, host} = :inet.gethostname()

    lease =
      PyJSON.object(
        owner_instance_id: "another",
        generation: 3,
        expires_at: System.os_time(:second) + 60.0,
        owner_host: to_string(host),
        owner_pid: String.to_integer(System.pid())
      )

    File.write!(Path.join(dir, "owner_lease.json"), PyJSON.encode!(lease))
    ActorBox.Conversations.Loaded.reset()

    assert {404, _} = send_json(:patch, "/api/conversations/#{hex}", PyJSON.object(title: "x"))
    assert {409, _} = send_json(:post, "/api/conversations/#{hex}/archive", nil)
    assert {404, _} = send_json(:delete, "/api/conversations/#{hex}", nil)

    # Expired: taken over, generation one more, held while loaded and
    # released when closed.
    File.write!(
      Path.join(dir, "owner_lease.json"),
      PyJSON.encode!(Object.put(lease, "expires_at", System.os_time(:second) - 1.0))
    )

    assert {200, _} = send_json(:patch, "/api/conversations/#{hex}", PyJSON.object(title: "x"))
    {:ok, held} = PyJSON.decode(File.read!(Path.join(dir, "owner_lease.json")))
    assert Object.get(held, "owner_instance_id") == ActorBox.Conversations.Lease.instance_id()
    assert Object.get(held, "generation") == 4
    ActorBox.Conversations.Loaded.shutdown()
    refute File.exists?(Path.join(dir, "owner_lease.json"))
  end

  test "a lease left by a dead process on this host is taken over" do
    root = start(PyJSON.object(session_key: true))
    assert {201, _} = send_json(:post, "/api/conversations", create_body(root, "plain", []))
    hex = String.replace(@ids["plain"], "-", "")
    dir = Path.join([root, "conversations", hex])
    {:ok, host} = :inet.gethostname()

    File.write!(
      Path.join(dir, "owner_lease.json"),
      PyJSON.encode!(
        PyJSON.object(
          owner_instance_id: "gone",
          generation: 1,
          expires_at: System.os_time(:second) + 60.0,
          owner_host: to_string(host),
          owner_pid: String.to_integer(System.pid()),
          owner_started_at: "1"
        )
      )
    )

    assert {200, _} = send_json(:patch, "/api/conversations/#{hex}", PyJSON.object(title: "x"))
  end

  test "loading reads meta.json again, so a later write keeps another server's rename" do
    root = start(PyJSON.object(session_key: true))
    assert {201, _} = send_json(:post, "/api/conversations", create_body(root, "plain", []))
    hex = String.replace(@ids["plain"], "-", "")
    dir = Path.join([root, "conversations", hex])

    # Another server renames and retags, then lets go; this one had it loaded.
    ActorBox.Conversations.Loaded.reset()
    meta = Path.join(dir, "meta.json")
    {:ok, stored} = PyJSON.decode(File.read!(meta))

    stored =
      stored
      |> Object.put("title", "Renamed elsewhere")
      |> Object.put("tags", PyJSON.object(team: "b"))

    File.write!(meta, PyJSON.encode!(stored))

    assert {200, _} =
             send_json(
               :patch,
               "/api/conversations/#{hex}",
               PyJSON.object(max_budget_per_run: 2.5)
             )

    {:ok, written} = PyJSON.decode(File.read!(meta))
    assert Object.get(written, "title") == "Renamed elsewhere"
    assert Object.get(written, "tags") == PyJSON.object(team: "b")
    {:ok, state} = PyJSON.decode(File.read!(Path.join(dir, "base_state.json")))
    assert Object.get(state, "max_budget_per_run") == 2.5
  end

  test "a loaded conversation reads meta.json again too: a title-only rename elsewhere survives" do
    root = start(PyJSON.object(session_key: true))
    assert {201, _} = send_json(:post, "/api/conversations", create_body(root, "plain", []))
    hex = String.replace(@ids["plain"], "-", "")
    dir = Path.join([root, "conversations", hex])
    assert ActorBox.Conversations.Loaded.loaded?(Path.join(root, "conversations"), hex)

    # Still loaded here; another server renames (meta.json only) and lets go.
    meta = Path.join(dir, "meta.json")
    {:ok, stored} = PyJSON.decode(File.read!(meta))
    File.write!(meta, PyJSON.encode!(Object.put(stored, "title", "Renamed elsewhere")))

    assert {200, _} =
             send_json(
               :patch,
               "/api/conversations/#{hex}",
               PyJSON.object(max_budget_per_run: 1.5)
             )

    {:ok, written} = PyJSON.decode(File.read!(meta))
    assert Object.get(written, "title") == "Renamed elsewhere"

    assert {200, _} = send_json(:post, "/api/conversations/#{hex}/archive", nil)
    {:ok, written} = PyJSON.decode(File.read!(meta))
    assert Object.get(written, "title") == "Renamed elsewhere"
  end

  test "reordered tags are no change: no event is logged" do
    root = start(PyJSON.object(session_key: true))
    tags = PyJSON.object(a: "1", b: "2")

    assert {201, _} =
             send_json(:post, "/api/conversations", create_body(root, "plain", tags: tags))

    hex = String.replace(@ids["plain"], "-", "")

    events = fn ->
      length(Path.wildcard(Path.join([root, "conversations", hex, "events", "event-*.json"])))
    end

    assert {200, _} = send_json(:patch, "/api/conversations/#{hex}", PyJSON.object(tags: tags))
    before = events.()

    assert {200, _} =
             send_json(
               :patch,
               "/api/conversations/#{hex}",
               PyJSON.object(tags: PyJSON.object(b: "2", a: "1"))
             )

    assert events.() == before
  end

  test "an explicit null idle TTL keeps conversations loaded; an omitted one is 20 minutes" do
    root = start(PyJSON.object(session_key: true))
    config = ActorBox.Config.current()
    dir = Path.join(root, "conversations")
    hex = String.replace(@ids["plain"], "-", "")
    assert {201, _} = send_json(:post, "/api/conversations", create_body(root, "plain", []))
    loaded = :sys.get_state(ActorBox.Conversations.Loaded)
    aged = Map.new(loaded, fn {k, e} -> {k, %{e | touched: e.touched - 1_201_000}} end)

    ActorBox.Config.put(%{
      config
      | extra: Map.put(config.extra, "conversation_idle_ttl_seconds", nil)
    })

    :sys.replace_state(ActorBox.Conversations.Loaded, fn _ -> aged end)
    send(ActorBox.Conversations.Loaded, :sweep)
    assert ActorBox.Conversations.Loaded.loaded?(dir, hex)

    ActorBox.Config.put(%{
      config
      | extra: Map.delete(config.extra, "conversation_idle_ttl_seconds")
    })

    send(ActorBox.Conversations.Loaded, :sweep)
    refute ActorBox.Conversations.Loaded.loaded?(dir, hex)
  end

  test "a writer's history read counts as activity for the idle timer" do
    root = start(PyJSON.object(session_key: true))
    dir = Path.join(root, "conversations")
    hex = String.replace(@ids["plain"], "-", "")
    assert {201, _} = send_json(:post, "/api/conversations", create_body(root, "plain", []))

    age = fn ->
      :sys.replace_state(ActorBox.Conversations.Loaded, fn st ->
        Map.new(st, fn {k, e} -> {k, %{e | touched: e.touched - 1_150_000}} end)
      end)
    end

    age.()
    assert {200, _} = send_json(:get, "/api/conversations/#{hex}/events/count", nil)
    age.()
    send(ActorBox.Conversations.Loaded, :sweep)
    assert ActorBox.Conversations.Loaded.loaded?(dir, hex)
  end

  test "an idle conversation is evicted by the sweep, without being asked for" do
    root = start(PyJSON.object(session_key: true))
    config = ActorBox.Config.current()

    ActorBox.Config.put(%{
      config
      | extra: Map.put(config.extra, "conversation_idle_ttl_seconds", 1)
    })

    assert {201, _} = send_json(:post, "/api/conversations", create_body(root, "plain", []))
    dir = Path.join(root, "conversations")
    hex = String.replace(@ids["plain"], "-", "")
    assert ActorBox.Conversations.Loaded.loaded?(dir, hex)
    Process.sleep(1100)
    send(ActorBox.Conversations.Loaded, :sweep)
    refute ActorBox.Conversations.Loaded.loaded?(dir, hex)
  end

  # _EventSubscriber's in-memory updated_at, saved when the conversation
  # closes: only that time, over meta.json as it is now.
  test "closing saves the activity time and keeps another server's rename" do
    root = start(PyJSON.object(session_key: true))
    assert {201, _} = send_json(:post, "/api/conversations", create_body(root, "plain", [], true))
    hex = String.replace(@ids["plain"], "-", "")
    meta = Path.join([root, "conversations", hex, "meta.json"])
    {:ok, created} = PyJSON.decode(File.read!(meta))

    Process.sleep(20)

    message =
      PyJSON.object(
        role: "user",
        content: [PyJSON.object(type: "text", text: "A note.")],
        run: false
      )

    assert {200, _} = send_json(:post, "/api/conversations/#{hex}/events", message)

    {200, info} = send_json(:get, "/api/conversations/#{hex}", nil)
    active = Object.get(info, "updated_at")
    assert active > Object.get(created, "updated_at")
    # Not saved yet, as in Python.
    {:ok, on_disk} = PyJSON.decode(File.read!(meta))
    assert Object.get(on_disk, "updated_at") == Object.get(created, "updated_at")

    # Another server renames it meanwhile (an earlier time than ours).
    File.write!(meta, PyJSON.encode!(Object.put(on_disk, "title", "Renamed elsewhere")))
    ActorBox.Conversations.Loaded.shutdown()

    {:ok, closed} = PyJSON.decode(File.read!(meta))
    assert Object.get(closed, "title") == "Renamed elsewhere"
    assert Object.get(closed, "updated_at") == active
  end

  test "a state written elsewhere keeps this server's unsaved activity time" do
    root = start(PyJSON.object(session_key: true))
    assert {201, _} = send_json(:post, "/api/conversations", create_body(root, "plain", [], true))
    hex = String.replace(@ids["plain"], "-", "")
    dir = Path.join([root, "conversations", hex])

    Process.sleep(20)

    message =
      PyJSON.object(
        role: "user",
        content: [PyJSON.object(type: "text", text: "A note.")],
        run: false
      )

    assert {200, _} = send_json(:post, "/api/conversations/#{hex}/events", message)
    {200, info} = send_json(:get, "/api/conversations/#{hex}", nil)
    active = Object.get(info, "updated_at")

    # Another server changes the state (a policy) and lets go.
    state_file = Path.join(dir, "base_state.json")
    {:ok, state} = PyJSON.decode(File.read!(state_file))

    File.write!(
      state_file,
      PyJSON.encode!(
        Object.put(state, "confirmation_policy", PyJSON.object(kind: "AlwaysConfirm"))
      )
    )

    assert {200, _} = send_json(:get, "/api/conversations/#{hex}/events/search", nil)
    {200, info} = send_json(:get, "/api/conversations/#{hex}", nil)
    assert Object.get(info, "updated_at") == active

    ActorBox.Conversations.Loaded.shutdown()
    {:ok, meta} = PyJSON.decode(File.read!(Path.join(dir, "meta.json")))
    assert Object.get(meta, "updated_at") == active
  end

  test "another live server's lease keeps meta.json from the close-time save" do
    root = start(PyJSON.object(session_key: true))
    assert {201, _} = send_json(:post, "/api/conversations", create_body(root, "plain", [], true))
    hex = String.replace(@ids["plain"], "-", "")
    dir = Path.join([root, "conversations", hex])
    meta = Path.join(dir, "meta.json")
    before = File.read!(meta)

    Process.sleep(20)

    message =
      PyJSON.object(
        role: "user",
        content: [PyJSON.object(type: "text", text: "A note.")],
        run: false
      )

    assert {200, _} = send_json(:post, "/api/conversations/#{hex}/events", message)

    {:ok, host} = :inet.gethostname()

    lease =
      PyJSON.object(
        owner_instance_id: "another",
        generation: 3,
        expires_at: System.os_time(:second) + 60.0,
        owner_host: to_string(host),
        owner_pid: String.to_integer(System.pid())
      )

    File.write!(Path.join(dir, "owner_lease.json"), PyJSON.encode!(lease))
    ActorBox.Conversations.Loaded.shutdown()
    assert File.read!(meta) == before
  end

  test "a loaded conversation holds its lease until the close-time save" do
    root = start(PyJSON.object(session_key: true))
    assert {201, _} = send_json(:post, "/api/conversations", create_body(root, "plain", [], true))
    hex = String.replace(@ids["plain"], "-", "")
    dir = Path.join([root, "conversations", hex])
    meta = Path.join(dir, "meta.json")
    lease = Path.join(dir, "owner_lease.json")
    before = File.read!(meta) |> PyJSON.decode() |> elem(1) |> Object.get("updated_at")
    # Held from creation, as EventService.start claims it.
    assert File.exists?(lease)

    Process.sleep(20)

    message =
      PyJSON.object(
        role: "user",
        content: [PyJSON.object(type: "text", text: "A note.")],
        run: false
      )

    assert {200, _} = send_json(:post, "/api/conversations/#{hex}/events", message)

    # Held as Python holds a loaded conversation's: another server's claim
    # is refused until this one is closed and has saved its updated_at.
    held = File.read!(lease) |> PyJSON.decode() |> elem(1)
    assert Object.get(held, "owner_instance_id") == ActorBox.Conversations.Lease.instance_id()
    assert Object.get(held, "expires_at") > System.os_time(:second)

    ActorBox.Conversations.Loaded.shutdown()
    refute File.exists?(lease)
    after_ = File.read!(meta) |> PyJSON.decode() |> elem(1) |> Object.get("updated_at")
    assert after_ > before
  end

  # _launch_prepared_conversation's locked recheck: the second of two
  # overlapping creates of one id reuses the first.
  test "overlapping creates of one id make one conversation" do
    root = start(PyJSON.object(session_key: true))
    body = create_body(root, "plain", [])

    statuses =
      for _ <- 1..4 do
        Task.async(fn -> elem(send_json(:post, "/api/conversations", body), 0) end)
      end
      |> Task.await_many(30_000)
      |> Enum.sort()

    assert statuses == [200, 200, 200, 201]
  end

  test "a create whose writes fail gives its lease back" do
    root = start(PyJSON.object(session_key: true))
    hex = String.replace(@ids["plain"], "-", "")
    dir = Path.join([root, "conversations", hex])
    # meta.json cannot be written: a folder is in its place.
    File.mkdir_p!(Path.join(dir, "meta.json/x"))

    # Raised as Python's OSError would be (a 500 from the server).
    assert_raise MatchError, fn ->
      send_json(:post, "/api/conversations", create_body(root, "plain", []))
    end

    refute File.exists?(Path.join(dir, "owner_lease.json"))
    refute ActorBox.Conversations.Lease.held?(dir)
    assert ActorBox.Conversations.EventLog.held() == []
  end

  test "closing does not recreate a conversation another server deleted" do
    root = start(PyJSON.object(session_key: true))
    assert {201, _} = send_json(:post, "/api/conversations", create_body(root, "plain", [], true))
    hex = String.replace(@ids["plain"], "-", "")
    dir = Path.join([root, "conversations", hex])

    message =
      PyJSON.object(
        role: "user",
        content: [PyJSON.object(type: "text", text: "A note.")],
        run: false
      )

    assert {200, _} = send_json(:post, "/api/conversations/#{hex}/events", message)
    # Its title call (to a closed port, retrying) would write into the
    # folder while it is removed.
    stop_titles()
    File.rm_rf!(dir)
    ActorBox.Conversations.Loaded.shutdown()
    refute File.exists?(dir)
  end

  test "a conversation met idle before the sweep is closed as the sweep closes it" do
    root = start(PyJSON.object(session_key: true))
    assert {201, _} = send_json(:post, "/api/conversations", create_body(root, "plain", [], true))
    dir = Path.join(root, "conversations")
    hex = String.replace(@ids["plain"], "-", "")
    meta = Path.join([dir, hex, "meta.json"])

    Process.sleep(20)

    message =
      PyJSON.object(
        role: "user",
        content: [PyJSON.object(type: "text", text: "A note.")],
        run: false
      )

    assert {200, _} = send_json(:post, "/api/conversations/#{hex}/events", message)
    {200, info} = send_json(:get, "/api/conversations/#{hex}", nil)

    # A goal judge still out (a stopped loop's) goes with the close.
    judge = spawn(fn -> Process.sleep(:infinity) end)
    :ets.insert(ActorBox.Conversations.Goal, {{:judge, Path.expand(Path.join(dir, hex)), judge}})

    :sys.replace_state(ActorBox.Conversations.Loaded, fn st ->
      Map.new(st, fn {k, e} -> {k, %{e | touched: e.touched - 1_300_000}} end)
    end)

    assert ActorBox.Conversations.Loaded.get(dir, hex) == nil
    refute Process.alive?(judge)
    {:ok, closed} = PyJSON.decode(File.read!(meta))
    assert Object.get(closed, "updated_at") == Object.get(info, "updated_at")
  end

  # A judge's answer as the first access after the idle TTL: the close is
  # finished (activity saved, hold given back) and the answer dropped, and
  # the judge is not killed in the middle of it.
  test "a judge answer that meets the idle close finishes the close and is dropped" do
    root = start(PyJSON.object(session_key: true))
    assert {201, _} = send_json(:post, "/api/conversations", create_body(root, "plain", [], true))
    dir = Path.join(root, "conversations")
    hex = String.replace(@ids["plain"], "-", "")
    conv_dir = Path.join(dir, hex)
    meta = Path.join(conv_dir, "meta.json")
    Process.sleep(20)

    message =
      PyJSON.object(
        role: "user",
        content: [PyJSON.object(type: "text", text: "A note.")],
        run: false
      )

    assert {200, _} = send_json(:post, "/api/conversations/#{hex}/events", message)
    {200, info} = send_json(:get, "/api/conversations/#{hex}", nil)
    test = self()

    # Two judges out; the first answers first.
    other = spawn(fn -> Process.sleep(:infinity) end)

    judge =
      spawn(fn ->
        receive do
          :answer ->
            :ok = ActorBox.Conversations.Goal.meter_judge(dir, hex, nil, nil, nil)
            send(test, :metered)
        end
      end)

    for pid <- [judge, other],
        do: :ets.insert(ActorBox.Conversations.Goal, {{:judge, Path.expand(conv_dir), pid}})

    :sys.replace_state(ActorBox.Conversations.Loaded, fn st ->
      Map.new(st, fn {k, e} -> {k, %{e | touched: e.touched - 1_300_000}} end)
    end)

    send(judge, :answer)
    assert_receive :metered, 5_000
    refute Process.alive?(other)
    refute ActorBox.Conversations.Loaded.loaded?(dir, hex)
    assert ActorBox.Conversations.EventLog.held() == []
    {:ok, closed} = PyJSON.decode(File.read!(meta))
    assert Object.get(closed, "updated_at") == Object.get(info, "updated_at")
  end

  # Python and actor-box act on one directory in turn, each reading what
  # the other wrote: actor-box creates and patches, Python patches, archives
  # and answers; actor-box reads Python's events and deletes. Runs when
  # ACTOR_BOX_PYTHON names the agent server's interpreter:
  #   ACTOR_BOX_PYTHON=$AGENT_SERVER/.venv/bin/python mix test --only python
  @tag :python
  test "live: Python and actor-box take turns on one directory" do
    python = System.fetch_env!("ACTOR_BOX_PYTHON")
    root = start(PyJSON.object(session_key: true))
    a = @ids["plain"]
    b = @ids["tagged"]
    c = @ids["child"]

    assert {201, _} =
             send_json(
               :post,
               "/api/conversations",
               create_body(root, "plain", tags: PyJSON.object(env: "qa"))
             )

    assert {201, _} = send_json(:post, "/api/conversations", create_body(root, "tagged", []))

    assert {201, _} =
             send_json(
               :post,
               "/api/conversations",
               create_body(root, "child",
                 workspace: PyJSON.object(working_dir: Path.join(root, "ws/plain"))
               )
               |> Object.put("parent_conversation_id", a)
             )

    assert {200, _} =
             send_json(:patch, "/api/conversations/#{a}", PyJSON.object(max_budget_per_run: 2))

    {200, ours_a} = send_json(:get, "/api/conversations/#{a}", nil)

    # Loaded here, so their leases are this server's: Python's writes are
    # refused, as a second Python server's would be.
    [held_patch, held_archive] =
      run_python(python, root, [
        %{method: "PATCH", path: "/api/conversations/#{a}", body: %{tags: %{env: "prod"}}},
        %{method: "POST", path: "/api/conversations/#{b}/archive"}
      ])

    assert Object.get(held_patch, "status") == 404
    assert Object.get(held_archive, "status") == 409

    # Closed here (this server stopping): the leases are given back.
    ActorBox.Conversations.Loaded.shutdown()

    steps = [
      %{method: "GET", path: "/api/conversations/#{a}"},
      %{method: "GET", path: "/api/conversations/#{c}"},
      %{method: "PATCH", path: "/api/conversations/#{a}", body: %{tags: %{env: "prod"}}},
      %{method: "POST", path: "/api/conversations/#{b}/archive"},
      %{method: "GET", path: "/api/conversations/#{a}/agent_final_response"},
      %{method: "GET", path: "/api/conversations/#{b}"}
    ]

    theirs = run_python(python, root, steps)
    [get_a, get_c, patch, archive, final, get_b] = theirs

    assert Object.get(get_a, "status") == 200
    {:ok, their_a} = PyJSON.decode(Object.get(get_a, "body"))
    assert normalize_json(their_a, root) == normalize_json(ours_a, root)
    assert Object.get(get_c, "status") == 200
    assert Object.get(patch, "status") == 200
    assert Object.get(archive, "status") == 200
    assert Object.get(final, "status") == 200
    assert Object.get(get_b, "status") == 200

    # A restart here, then actor-box reads what Python wrote.
    ActorBox.Conversations.Catalog.reset()
    ActorBox.Conversations.Loaded.reset()

    {200, info} = send_json(:get, "/api/conversations/#{a}", nil)
    assert Object.get(info, "tags") == PyJSON.object(env: "prod")
    {200, info} = send_json(:get, "/api/conversations/#{b}", nil)
    assert Object.get(Object.get(info, "runtime_info"), "runtime_status") == "missing"
    assert {410, _} = send_json(:patch, "/api/conversations/#{b}", PyJSON.object(title: "x"))
    assert {200, _} = send_json(:get, "/api/conversations/#{b}/agent_final_response", nil)

    assert {200, _} =
             send_json(:patch, "/api/conversations/#{a}", PyJSON.object(max_budget_per_run: 4))

    events = Path.join([root, "conversations", String.replace(a, "-", ""), "events"])
    names = events |> File.ls!() |> Enum.filter(&String.starts_with?(&1, "event-")) |> Enum.sort()
    # Ours (budget), Python's (tags), ours (budget).
    assert length(names) == 3
    assert File.exists?(Path.join(events, ".eventlog-len-3.marker"))

    assert {200, _} = send_json(:delete, "/api/conversations/#{b}", nil)
    assert {200, _} = send_json(:delete, "/api/conversations/#{a}", nil)

    # And Python sees the orphaned child after the deletes.
    [count, get_child] =
      run_python(python, root, [
        %{method: "GET", path: "/api/conversations/count"},
        %{method: "GET", path: "/api/conversations/#{c}"}
      ])

    assert Object.get(count, "body") == "1"
    {:ok, child} = PyJSON.decode(Object.get(get_child, "body"))
    assert Object.get(child, "parent_conversation_id") == a
  end

  ## Replay

  defp replay(scenario) do
    config = Object.get(scenario, "config")
    root = new_root()
    expected = lay_down(root, Object.get(scenario, "store"))
    signer = configure(root, config)

    Enum.reduce(Object.get(scenario, "steps"), expected, fn step, expected ->
      if Object.has_key?(step, "write") do
        lay_file(root, step)
        expected
      else
        check_step(step, root, signer, expected)
      end
    end)
  end

  # A file the generator laid down under the root; nothing is answered.
  defp lay_file(root, step) do
    path = Path.join(root, Object.get(step, "write"))
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, resolve(Object.get(step, "text"), root))
  end

  defp check_step(step, root, signer, expected) do
    name = Object.get(step, "name")
    conn = request(step, root, signer)

    assert conn.status == Object.get(step, "status"),
           "#{name}: status #{conn.status} #{conn.resp_body}"

    assert content_type(conn) == Object.get(step, "content_type"), "#{name}: content type"

    want = Object.get(step, "response")
    got = answer(normalize(conn.resp_body, root))

    assert got == want,
           "#{name}: body differs\n#{diff(PyJSON.encode!(want), PyJSON.encode!(got))}"

    expected =
      Enum.reduce(Object.get(step, "changes").pairs, expected, fn
        {file, nil}, acc ->
          Map.delete(acc, file)

        {file, entry}, acc ->
          Map.put(acc, file, {Object.get(entry, "text"), Object.get(entry, "mode")})
      end)

    actual = tree(root)

    for file <- Enum.uniq(Map.keys(expected) ++ Map.keys(actual)) |> Enum.sort() do
      want = Map.get(expected, file)
      got = Map.get(actual, file)

      assert got == want,
             "#{name}: #{file} differs\n" <>
               diff(inspect(want), inspect(got))
    end

    expected
  end

  # The title calls the tests' messages start (to a closed port, so they
  # retry for a while): ended, so none writes into a removed folder or
  # outlives its test.
  defp stop_titles do
    for {_, pid} <- :ets.match_object(ActorBox.Conversations.Run, {{:title, :_}, :_}),
        is_pid(pid) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)

      receive do
        {:DOWN, ^ref, _, _, _} -> :ok
      end
    end

    :ets.match_delete(ActorBox.Conversations.Run, {{:title, :_}, :_})
  end

  defp new_root do
    Path.join(
      System.tmp_dir!(),
      "actor-box-life-#{Base.encode32(:crypto.strong_rand_bytes(5), case: :lower)}"
    )
  end

  # The store as laid down, normalized: what the directory must hold first.
  defp lay_down(root, store) do
    File.mkdir_p!(Path.join(root, "conversations"))

    for {name, file} <- (store && store.pairs) || [], into: %{} do
      path = Path.join([root, "conversations", name])
      File.mkdir_p!(Path.dirname(path))
      text = String.replace(Object.get(file, "text"), "{root}", root)
      File.write!(path, text)
      "0o" <> mode = Object.get(file, "mode")
      File.chmod!(path, String.to_integer(mode, 8))
      {normalize(name, root), {normalize(text, root), Object.get(file, "mode")}}
    end
  end

  defp tree(root) do
    base = Path.join(root, "conversations")

    for path <- Path.wildcard(Path.join(base, "**"), match_dot: true),
        File.regular?(path),
        Path.basename(path) != "owner_lease.json",
        into: %{} do
      mode = File.stat!(path).mode |> Bitwise.band(0o777) |> Integer.to_string(8)

      {normalize(Path.relative_to(path, base), root),
       {normalize(File.read!(path), root), "0o" <> mode}}
    end
  end

  defp normalize(text, root) do
    ids = Map.values(@ids)

    text
    |> String.replace(root, "{root}")
    |> then(&Regex.replace(@time, &1, "{time}"))
    |> then(&Regex.replace(@uuid, &1, fn id -> if id in ids, do: id, else: "{uuid}" end))
    |> then(&Regex.replace(@fernet, &1, "{fernet}"))
  end

  defp normalize_json(value, root) do
    {:ok, value} = value |> PyJSON.encode!() |> normalize(root) |> PyJSON.decode()
    value
  end

  defp start(config) do
    root = new_root()
    lay_down(root, nil)
    configure(root, config)
    root
  end

  defp configure(root, config) do
    signer = TokenSigner.new_key("qa-kid")
    jwt? = Object.get(config, "jwt") == true
    System.put_env("OH_PERSISTENCE_DIR", Path.join(root, "persist"))

    # The session key goes in the config file, as the generator passes it
    # to Config: from the environment it would double as the secret key.
    keys = if Object.get(config, "session_key", true) and not jwt?, do: [@session_key], else: []
    File.write!(root <> "-config.json", JSON.encode!(%{session_api_keys: keys}))

    env =
      %{
        "OH_CONVERSATIONS_PATH" => Path.join(root, "conversations"),
        "OH_WORKSPACE_PATH" => Path.join(root, "workspace"),
        "OH_CONVERSATION_WORKTREE_ROOT" => Path.join(root, "worktrees")
      }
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

  defp request(step, root, signer) do
    headers =
      case Object.get(step, "auth", "key") do
        "key" ->
          [{"x-session-api-key", @session_key}]

        "none" ->
          []

        "write" ->
          [{"authorization", "Bearer " <> TokenSigner.sign(signer)}]

        "read" ->
          [{"authorization", "Bearer " <> TokenSigner.sign(signer, %{"scope" => "api:read"})}]
      end

    method = Object.get(step, "method") |> String.downcase() |> String.to_atom()
    path = resolve(Object.get(step, "path"), root)

    {body, headers} =
      if Object.has_key?(step, "body"),
        do:
          {resolve(PyJSON.encode!(Object.get(step, "body")), root),
           [{"content-type", "application/json"} | headers]},
        else: {nil, headers}

    headers
    |> Enum.reduce(conn(method, path, body), fn {k, v}, c -> Plug.Conn.put_req_header(c, k, v) end)
    |> ActorBox.Router.call([])
  end

  defp send_json(method, path, body) do
    conn =
      if body != nil,
        do:
          conn(method, path, PyJSON.encode!(body))
          |> Plug.Conn.put_req_header("content-type", "application/json"),
        else: conn(method, path)

    conn =
      conn
      |> Plug.Conn.put_req_header("x-session-api-key", @session_key)
      |> ActorBox.Router.call([])

    {:ok, answer} = PyJSON.decode(conn.resp_body)
    {conn.status, answer}
  end

  # `runnable`: an OpenAI-compatible endpoint, so a message is taken (no
  # call is made without `run`).
  defp create_body(root, name, extra, runnable \\ false) do
    llm =
      if runnable,
        do:
          PyJSON.object(
            model: "openai/fake-model",
            api_key: "sk-qa-key",
            base_url: "http://127.0.0.1:9/v1"
          ),
        else: PyJSON.object(model: "placeholder/model", api_key: "sk-qa-key")

    base =
      PyJSON.object(
        conversation_id: @ids[name],
        workspace: PyJSON.object(working_dir: Path.join(root, "ws/#{name}")),
        agent_settings: PyJSON.object(llm: llm)
      )

    Enum.reduce(extra, base, fn {k, v}, acc -> Object.put(acc, to_string(k), v) end)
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
          Path.expand("scripts/fixtures/check_conversations_lifecycle.py"),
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
