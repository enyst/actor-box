defmodule ActorBox.VSCodeHTTPTest do
  # test/fixtures/vscode_http.json is the Python server's answers to the VS
  # Code routes (scripts/fixtures/gen_vscode_http.py). Each scenario starts
  # the VS Code service on a stand-in code-server (its `lib/node` saves the
  # config it reads and says it is ready), with the scenario's config, then
  # every step must answer the same status and JSON body, `{token}`
  # standing for the connection token and `{root}` for the root.
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import Plug.Test

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  @fixture_path "test/fixtures/vscode_http.json"
  @external_resource @fixture_path

  {:ok, fixture} = PyJSON.decode(File.read!(@fixture_path))
  @session_key Object.get(fixture, "session_key")
  @port Object.get(fixture, "port")
  @conversation Object.get(fixture, "conversation")

  @node """
  #!/bin/sh
  cat > "$(dirname "$0")/../received.json"
  echo $$ > "$(dirname "$0")/../pid"
  echo "OpenHands editor ready"
  exec sleep 600
  """

  setup do
    previous = ActorBox.Config.current()
    env = Map.new(~w(CODE_SERVER_ROOT OH_PERSISTENCE_DIR), &{&1, System.get_env(&1)})

    on_exit(fn ->
      ActorBox.Config.put(previous)

      for {name, value} <- env,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))

      ActorBox.VSCode.restart()
    end)

    :ok
  end

  for scenario <- Object.get(fixture, "scenarios") do
    @scenario scenario
    test "the Python server's answers: #{Object.get(scenario, "name")}" do
      replay(@scenario)
    end
  end

  test "stopping the server ends the adapter and frees the port" do
    {root, cs} = start(%Object{}, true)
    assert ActorBox.VSCode.running?()
    pid = cs |> Path.join("pid") |> File.read!() |> String.trim()
    assert File.exists?("/proc/#{pid}")

    ActorBox.Config.put(%{
      ActorBox.Config.current()
      | extra: Map.put(ActorBox.Config.current().extra, "enable_vscode", false)
    })

    :ok = ActorBox.VSCode.restart()
    refute ActorBox.VSCode.running?()
    refute File.exists?("/proc/#{pid}")
    assert {:ok, socket} = :gen_tcp.listen(@port, ip: {127, 0, 0, 1})
    :gen_tcp.close(socket)
    File.rm_rf!(root)
  end

  test "a start that times out stops the adapter it spawned" do
    Application.put_env(:actor_box, :vscode_startup_ms, 500)
    on_exit(fn -> Application.delete_env(:actor_box, :vscode_startup_ms) end)

    {root, cs} =
      start(%Object{}, true, """
      #!/bin/sh
      echo $$ > "$(dirname "$0")/../pid"
      exec sleep 600
      """)

    refute ActorBox.VSCode.running?()
    pid = cs |> Path.join("pid") |> File.read!() |> String.trim()
    refute File.exists?("/proc/#{pid}")
    File.rm_rf!(root)
  end

  test "an adapter that ignores SIGTERM is killed" do
    {root, cs} =
      start(%Object{}, true, """
      #!/bin/sh
      trap '' TERM
      cat > /dev/null
      echo $$ > "$(dirname "$0")/../pid"
      echo "OpenHands editor ready"
      while :; do sleep 1; done
      """)

    assert ActorBox.VSCode.running?()
    pid = cs |> Path.join("pid") |> File.read!() |> String.trim()
    config = ActorBox.Config.current()
    ActorBox.Config.put(%{config | extra: Map.put(config.extra, "enable_vscode", false)})
    :ok = ActorBox.VSCode.restart()
    refute File.exists?("/proc/#{pid}")
    File.rm_rf!(root)
  end

  test "a child that outlives its adapter is stopped with the application" do
    {root, _} =
      start(%Object{}, true, """
      #!/bin/sh
      cat > /dev/null
      perl -MIO::Socket::INET -e '$s = IO::Socket::INET->new(LocalAddr => "127.0.0.1:#{@port}", Listen => 1, ReuseAddr => 1) or die; sleep 600' >/dev/null 2>&1 </dev/null &
      while ! perl -MIO::Socket::INET -e 'IO::Socket::INET->new("127.0.0.1:#{@port}") or exit 1'; do sleep 0.05; done
      echo "OpenHands editor ready"
      """)

    wait_until(fn -> not ActorBox.VSCode.running?() end)
    refute port_free?()
    :ok = Supervisor.terminate_child(ActorBox.Supervisor, ActorBox.VSCode)
    assert port_free?()
    {:ok, _} = Supervisor.restart_child(ActorBox.Supervisor, ActorBox.VSCode)
    File.rm_rf!(root)
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(50) && wait_until(fun, tries - 1)
    end
  end

  defp port_free? do
    case :gen_tcp.listen(@port, ip: {127, 0, 0, 1}, reuseaddr: true) do
      {:ok, socket} -> :gen_tcp.close(socket) == :ok
      _ -> false
    end
  end

  test "an adapter that exits before it is ready fails at once" do
    {time, {root, _}} =
      :timer.tc(fn ->
        start(%Object{}, true, """
        #!/bin/sh
        exit 3
        """)
      end)

    refute ActorBox.VSCode.running?()
    assert time < 3_000_000
    File.rm_rf!(root)
  end

  test "the application gives the server time to stop" do
    assert ActorBox.VSCode.child_spec(nil).shutdown > 10_000
  end

  test "VS Code settings are read as pydantic reads them" do
    {root, _} = start(PyJSON.object(enable_vscode: "off"), false)
    refute ActorBox.VSCode.enabled?()

    for bad <- [0, 65_536, "x", "47815/"] do
      path = Path.join(root, "bad.json")
      File.write!(path, JSON.encode!(%{"vscode_port" => bad}))
      assert_raise ArgumentError, fn -> ActorBox.Config.load(%{}, path) end
    end

    File.rm_rf!(root)
  end

  defp start(config, code_server?, node \\ @node) do
    tmp = Path.join(System.tmp_dir!(), "qa-vscode-#{Base.encode16(:crypto.strong_rand_bytes(6))}")
    File.mkdir_p!(tmp)
    root = ActorBox.Static.realpath(tmp)
    cs = Path.join(root, "code-server")

    if code_server? do
      File.mkdir_p!(Path.join(cs, "bin"))
      File.write!(Path.join([cs, "bin", "code-server"]), "")
      File.mkdir_p!(Path.join(cs, "lib"))
      File.write!(Path.join([cs, "lib", "node"]), node)
      File.chmod!(Path.join([cs, "lib", "node"]), 0o755)
    end

    System.put_env("CODE_SERVER_ROOT", cs)
    System.put_env("OH_PERSISTENCE_DIR", Path.join(root, "persist"))
    config_path = Path.join(root, "config.json")

    File.write!(
      config_path,
      PyJSON.encode!(
        config
        |> Object.put("session_api_keys", [@session_key])
        |> then(
          &if(Object.has_key?(&1, "vscode_port"),
            do: &1,
            else: Object.put(&1, "vscode_port", @port)
          )
        )
      )
    )

    env = %{"OH_CONVERSATIONS_PATH" => Path.join(root, "conversations")}
    ActorBox.Config.put(ActorBox.Config.load(env, config_path))
    :ok = ActorBox.VSCode.restart()
    {root, cs}
  end

  defp replay(scenario) do
    busy =
      if Object.get(scenario, "busy") do
        {:ok, socket} = :gen_tcp.listen(@port, ip: {127, 0, 0, 1}, reuseaddr: true)
        socket
      end

    {root, cs} = start(Object.get(scenario, "config"), Object.get(scenario, "code_server"))
    steps = Object.get(scenario, "steps")

    if Enum.any?(steps, &String.contains?(Object.get(&1, "path"), "{conversation}")) do
      File.mkdir_p!(Path.join(root, "ws"))

      body =
        PyJSON.object(
          conversation_id: @conversation,
          workspace: PyJSON.object(working_dir: Path.join(root, "ws")),
          agent_settings:
            PyJSON.object(llm: PyJSON.object(model: "placeholder/model", api_key: "k"))
        )

      conn =
        conn(:post, "/api/conversations", PyJSON.encode!(body))
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.Conn.put_req_header("x-session-api-key", @session_key)
        |> ActorBox.Router.call([])

      assert conn.status in [200, 201], conn.resp_body
    end

    Enum.reduce(steps, nil, fn step, token ->
      path = String.replace(Object.get(step, "path"), "{conversation}", @conversation)
      conn = get(path)
      token = token || found_token(conn.resp_body)
      {:ok, got} = PyJSON.decode(norm(conn.resp_body, root, token))

      assert {conn.status, got} == {Object.get(step, "status"), Object.get(step, "body")},
             "#{Object.get(scenario, "name")}: GET #{Object.get(step, "path")}"

      token
    end)
    |> then(fn token ->
      received = Path.join(cs, "received.json")

      got =
        if File.exists?(received) do
          {:ok, value} = PyJSON.decode(norm(File.read!(received), root, token))
          # Compared as JSON: the adapter reads it whatever the key order.
          Map.new(value.pairs)
        end

      want = Object.get(scenario, "received")
      assert got == (want && Map.new(want.pairs))
    end)

    if busy, do: :gen_tcp.close(busy)
    File.rm_rf!(root)
  end

  defp found_token(body) do
    case Regex.run(~r/tkn=([0-9a-f]{64})/, body) do
      [_, token] -> token
      nil -> nil
    end
  end

  defp norm(text, root, token) do
    text = if token, do: String.replace(text, token, "{token}"), else: text
    String.replace(text, root, "{root}")
  end

  # Python's TestClient sends the path as written (spaces and all); here
  # the query is encoded as httpx encodes it.
  defp get(path) do
    [p | q] = String.split(path, "?", parts: 2)

    query =
      case q do
        [] -> ""
        [raw] -> raw |> String.split("#") |> hd() |> String.replace(" ", "%20")
      end

    conn(:get, if(query == "", do: p, else: p <> "?" <> query))
    |> Plug.Conn.put_req_header("x-session-api-key", @session_key)
    |> ActorBox.Router.call([])
  end
end
