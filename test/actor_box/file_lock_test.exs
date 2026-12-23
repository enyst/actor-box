defmodule ActorBox.FileLockTest do
  # The stores' OS lock (`flock(2)` held by a `flock` port): it excludes
  # other processes, in this VM and outside it, gives up after the timeout
  # with the store's 503, and is released when its holder dies. The Python
  # SDK's own FileLock is checked against it in the :python tests below.
  use ExUnit.Case, async: false

  @moduletag :capture_log
  @moduletag :tmp_dir

  import Plug.Test

  alias ActorBox.FileLock
  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  @session_key "qa-file-lock-key"
  @short 600

  setup %{tmp_dir: dir} do
    assert FileLock.flock(), "these tests need util-linux flock on PATH"
    previous = ActorBox.Config.current()
    previous_dir = System.get_env("OH_PERSISTENCE_DIR")
    Application.put_env(:actor_box, :file_lock_timeout_ms, @short)

    on_exit(fn ->
      Application.delete_env(:actor_box, :file_lock_timeout_ms)
      ActorBox.Config.put(previous)

      if previous_dir,
        do: System.put_env("OH_PERSISTENCE_DIR", previous_dir),
        else: System.delete_env("OH_PERSISTENCE_DIR")
    end)

    %{lock: Path.join(dir, ".profiles.lock")}
  end

  describe "the lock" do
    test "a second holder in this VM waits, then gives up with Busy", %{lock: lock} do
      holder = hold_in_process(lock)

      started = System.monotonic_time(:millisecond)

      error =
        assert_raise FileLock.Busy, fn ->
          FileLock.with_lock(lock, fn -> :never end, busy: "Store is busy.")
        end

      waited = System.monotonic_time(:millisecond) - started
      assert error.message == "Store is busy."
      assert waited >= @short - 50 and waited < @short + 2_000

      release(holder)
      assert FileLock.with_lock(lock, fn -> :ran end) == :ran
    end

    test "a waiter gets the lock as soon as the holder lets go", %{lock: lock} do
      Application.put_env(:actor_box, :file_lock_timeout_ms, 5_000)
      holder = hold_in_process(lock)
      waiter = Task.async(fn -> FileLock.with_lock(lock, fn -> System.monotonic_time() end) end)
      Process.sleep(200)
      released = System.monotonic_time()
      release(holder)
      got = Task.await(waiter)
      assert got >= released
      assert System.convert_time_unit(got - released, :native, :millisecond) < 1_000
    end

    test "a holder that dies releases the lock", %{lock: lock} do
      holder = hold_in_process(lock)
      Process.exit(holder, :kill)
      assert FileLock.with_lock(lock, fn -> :ran end) == :ran
    end

    test "re-entrant within a process", %{lock: lock} do
      assert FileLock.with_lock(lock, fn ->
               FileLock.with_lock(lock, fn -> FileLock.with_lock(lock, fn -> :inner end) end)
             end) == :inner

      # ...and released by the outermost exit, also when the body raises.
      assert_raise RuntimeError, fn ->
        FileLock.with_lock(lock, fn -> FileLock.with_lock(lock, fn -> raise "boom" end) end)
      end

      refute Process.get({FileLock, lock})
      assert flock_free?(lock)
    end

    test "excludes, and is excluded by, another OS process", %{lock: lock} do
      FileLock.with_lock(lock, fn -> refute flock_free?(lock) end)
      assert flock_free?(lock)

      port = external_hold(lock)
      assert_raise FileLock.Busy, fn -> FileLock.with_lock(lock, fn -> :never end) end
      Port.close(port)
      assert eventually(fn -> FileLock.with_lock(lock, fn -> :ran end) == :ran end)
    end

    test "the lock file is created as filelock creates it and left in place", %{
      tmp_dir: dir,
      lock: lock
    } do
      FileLock.with_lock(lock, fn -> :ok end)
      # Mode 0o666 less the umask, like any file created with the default mode.
      File.write!(Path.join(dir, "reference"), "")
      assert mode(lock) == mode(Path.join(dir, "reference"))
      assert File.read!(lock) == ""
    end

    test "a lock file that cannot be created raises Python's OSError", %{tmp_dir: dir} do
      error =
        assert_raise FileLock.OpenError, fn ->
          FileLock.with_lock(Path.join([dir, "missing", ".x.lock"]), fn -> :never end)
        end

      assert error.message =~ ~r/^\[Errno 2\] No such file or directory: ['"].*\.x\.lock['"]$/
    end
  end

  describe "the routes" do
    setup %{tmp_dir: dir} do
      System.put_env("OH_PERSISTENCE_DIR", dir)

      ActorBox.Config.put(
        ActorBox.Config.load(
          %{"OH_SESSION_API_KEYS_0" => @session_key},
          Path.join(dir, "config.json")
        )
      )

      :ok
    end

    for {store, lock, method, path, body, message} <- [
          {"LLM profiles", "profiles/.profiles.lock", :post, "/api/profiles/qa-busy",
           ~s({"llm": {"model": "openai/qa-busy"}}), "Profile store is busy. Please retry."},
          {"agent profiles", "agent-profiles/.agent-profiles.lock", :get,
           "/api/agent-profiles/qa-busy", nil, "Profile store is busy. Please retry."},
          {"meta-profiles", "meta-profiles/.meta-profiles.lock", :delete,
           "/api/meta-profiles/qa-busy", nil, "Meta-profile store is busy. Please retry."},
          {"provider connections", "provider-connections/.provider-connections.lock", :get,
           "/api/llm/provider-connections", nil, "Profile store is busy. Please retry."}
        ] do
      @lock lock
      @request {method, path, body}
      @message message
      test "#{store}: another process holding the lock is a 503", %{tmp_dir: dir} do
        lock = Path.join(dir, @lock)
        File.mkdir_p!(Path.dirname(lock))
        port = external_hold(lock)
        {method, path, body} = @request

        busy = Task.async(fn -> call(method, path, body) end)
        # Other requests are answered while that one waits.
        Process.sleep(100)
        assert call(:get, "/alive", nil).status == 200
        assert Task.yield(busy, 0) == nil

        conn = Task.await(busy)
        assert conn.status == 503

        assert conn.resp_body ==
                 PyJSON.encode!(
                   PyJSON.object(detail: "Internal Server Error", exception: "503: " <> @message)
                 )

        Port.close(port)
        assert eventually(fn -> call(method, path, body).status != 503 end)
      end
    end
  end

  # Python's settings, secrets and workspaces stores take a bare
  # `fcntl.flock(LOCK_EX)` on `.settings.lock` / `.secrets.lock` /
  # `.workspaces.lock`: no timeout, so a request waits for the other
  # process as long as it holds the lock, then goes through.
  describe "the settings, secrets and workspaces locks" do
    setup %{tmp_dir: dir} do
      System.put_env("OH_PERSISTENCE_DIR", dir)

      ActorBox.Config.put(
        ActorBox.Config.load(
          %{"OH_SESSION_API_KEYS_0" => @session_key},
          Path.join(dir, "config.json")
        )
      )

      :ok
    end

    for {name, lock, method, path, body} <- [
          {"settings", ".settings.lock", :patch, "/api/settings",
           ~s({"misc_settings_diff": {"qa": 1}})},
          {"secrets", ".secrets.lock", :put, "/api/settings/secrets",
           ~s({"name": "QA_LOCK", "value": "v"})},
          {"workspaces", ".workspaces.lock", :post, "/api/workspaces",
           ~s({"workspaces": [{"id": "/qa/lock", "name": "lock", "path": "/qa/lock"}]})}
        ] do
      @lock lock
      @request {method, path, body}
      test "#{name}: another process holding the lock makes the write wait, with no timeout",
           %{tmp_dir: dir} do
        lock = Path.join(dir, @lock)
        port = external_hold(lock)
        {method, path, body} = @request

        write = Task.async(fn -> call(method, path, body) end)
        # Past the profile stores' (shortened) timeout, and still waiting.
        Process.sleep(FileLock.timeout_ms() + 300)
        assert call(:get, "/alive", nil).status == 200
        assert Task.yield(write, 0) == nil

        Port.close(port)
        assert Task.await(write).status == 200
      end
    end
  end

  ## Python's FileLock

  # ACTOR_BOX_PYTHON names the agent server's interpreter:
  #   ACTOR_BOX_PYTHON=$AGENT_SERVER/.venv/bin/python mix test --only python
  describe "Python's FileLock" do
    @describetag :python

    setup %{tmp_dir: dir} do
      System.put_env("OH_PERSISTENCE_DIR", dir)

      ActorBox.Config.put(
        ActorBox.Config.load(
          %{"OH_SESSION_API_KEYS_0" => @session_key},
          Path.join(dir, "config.json")
        )
      )

      :ok
    end

    test "a Python holder makes the route wait out the timeout and answer 503", %{tmp_dir: dir} do
      lock = Path.join(dir, "profiles/.profiles.lock")
      File.mkdir_p!(Path.dirname(lock))
      python = python_hold(lock)

      started = System.monotonic_time(:millisecond)
      conn = call(:post, "/api/profiles/qa-busy", ~s({"llm": {"model": "openai/qa-busy"}}))
      waited = System.monotonic_time(:millisecond) - started

      assert conn.status == 503
      assert waited >= @short - 50

      assert conn.resp_body ==
               ~s({"detail":"Internal Server Error","exception":"503: Profile store is busy. Please retry."})

      refute File.exists?(Path.join(dir, "profiles/qa-busy.json"))
      python_release(python)

      assert call(:post, "/api/profiles/qa-busy", ~s({"llm": {"model": "openai/qa-busy"}})).status ==
               201
    end

    for {kind, lock, message} <- [
          {"llm", "profiles/.profiles.lock", "Profile store is busy. Please retry."},
          {"agent", "agent-profiles/.agent-profiles.lock",
           "Profile store is busy. Please retry."},
          {"meta", "meta-profiles/.meta-profiles.lock",
           "Meta-profile store is busy. Please retry."},
          {"provider", "provider-connections/.provider-connections.lock",
           "Profile store is busy. Please retry."}
        ] do
      @kind kind
      @lock lock
      @message message
      test "actor-box holding the #{kind} store's lock blocks the SDK's store", %{tmp_dir: dir} do
        lock = Path.join(dir, @lock)
        File.mkdir_p!(Path.dirname(lock))

        # actor-box creates the lock file: the SDK opens it as its own.
        held =
          FileLock.with_lock(lock, fn -> python_try(@kind, dir) end)

        assert Object.get(held, "result") == "LockTimeout"
        assert Object.get(held, "detail") == @message

        free = python_try(@kind, dir)
        assert Object.get(free, "result") == "acquired"
        assert Object.get(free, "mode") == "0o" <> Integer.to_string(mode(lock), 8)
      end
    end

    test "the SDK creates the lock file with the mode actor-box gives it", %{tmp_dir: dir} do
      python_try("llm", Path.join(dir, "py"))
      FileLock.with_lock(Path.join(dir, "ours.lock"), fn -> :ok end)

      assert mode(Path.join(dir, "py/profiles/.profiles.lock")) ==
               mode(Path.join(dir, "ours.lock"))
    end
  end

  ## Helpers

  defp call(method, path, body) do
    conn = conn(method, path, body)

    conn =
      if body, do: Plug.Conn.put_req_header(conn, "content-type", "application/json"), else: conn

    conn
    |> Plug.Conn.put_req_header("x-session-api-key", @session_key)
    |> ActorBox.Router.call([])
  end

  # An Erlang process holding the lock until told to let go.
  defp hold_in_process(lock) do
    test = self()

    pid =
      spawn(fn ->
        FileLock.with_lock(lock, fn ->
          send(test, {:held, self()})

          receive do
            :release -> :ok
          end
        end)

        send(test, {:released, self()})
      end)

    assert_receive {:held, ^pid}, 5_000
    pid
  end

  defp release(pid) do
    send(pid, :release)
    assert_receive {:released, ^pid}, 5_000
  end

  # util-linux flock holding the lock, as the harness does; closing the port
  # ends `cat`, which lets it go.
  defp external_hold(lock) do
    port =
      Port.open({:spawn_executable, FileLock.flock()}, [
        :binary,
        args: ["-x", lock, "/bin/sh", "-c", "echo held; exec cat > /dev/null"]
      ])

    assert_receive {^port, {:data, "held\n"}}, 5_000
    port
  end

  defp flock_free?(lock) do
    {_, status} = System.cmd(FileLock.flock(), ["--nonblock", lock, "true"])
    status == 0
  end

  defp python, do: System.fetch_env!("ACTOR_BOX_PYTHON")
  defp script, do: Path.expand("scripts/fixtures/store_lock.py")

  defp python_hold(lock) do
    port =
      Port.open({:spawn_executable, python()}, [
        :binary,
        :exit_status,
        args: ["-I", script(), "hold", lock],
        cd: System.tmp_dir!(),
        env: [{~c"OPENHANDS_SUPPRESS_BANNER", ~c"1"}]
      ])

    assert_receive {^port, {:data, "held\n"}}, 30_000
    port
  end

  defp python_release(port) do
    Port.command(port, "\n")
    assert_receive {^port, {:exit_status, 0}}, 10_000
  end

  defp python_try(kind, profile_dir) do
    {out, 0} =
      System.cmd(python(), ["-I", script(), "try", kind, profile_dir, "0.3"],
        cd: System.tmp_dir!(),
        env: [{"OPENHANDS_SUPPRESS_BANNER", "1"}],
        # The store's own error log goes to stderr; the JSON is the last line.
        stderr_to_stdout: true
      )

    {:ok, result} = out |> String.split("\n", trim: true) |> List.last() |> PyJSON.decode()
    result
  end

  defp eventually(fun, tries \\ 50) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)
end
