defmodule ActorBox.GitHTTPTest do
  # test/fixtures/git_http.json is the Python server's answers to the git
  # routes (scripts/fixtures/gen_git_http.py). Each scenario builds its
  # repositories under a fresh root with the recorded setup commands (a
  # pinned git environment, so commit ids match), then every step must
  # answer the same status and JSON body, `{root}` standing for the root.
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import Plug.Test

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  @fixture_path "test/fixtures/git_http.json"
  @external_resource @fixture_path

  {:ok, fixture} = PyJSON.decode(File.read!(@fixture_path))
  @session_key Object.get(fixture, "session_key")
  @git_env Object.get(fixture, "git_env").pairs
  @env_names ~w(HOME OH_PERSISTENCE_DIR OPENHANDS_AGENT_SERVER_CONFIG_PATH) ++
               Enum.map(Object.get(fixture, "git_env").pairs, &elem(&1, 0))

  setup do
    previous = ActorBox.Config.current()
    env = Map.new(@env_names, &{&1, System.get_env(&1)})

    on_exit(fn ->
      ActorBox.Config.put(previous)

      for {name, value} <- env,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
    end)

    :ok
  end

  for scenario <- Object.get(fixture, "scenarios") do
    @scenario scenario
    test "the Python server's answers: #{Object.get(scenario, "name")}" do
      replay(@scenario)
    end
  end

  test "a conversation's alias checks the conversation first" do
    root = fresh_root()

    conn = get("/api/conversations/not-a-uuid/git/commits/zz/changes")
    assert conn.status == 422
    {:ok, body} = PyJSON.decode(conn.resp_body)
    locs = Enum.map(Object.get(body, "detail"), &Object.get(&1, "loc"))
    assert locs == [["path", "runtime_conversation_id"], ["path", "sha"], ["query", "path"]]

    conn = get("/api/conversations/#{String.duplicate("a", 32)}/git/changes?path=#{root}")
    assert conn.status == 404
    File.rm_rf!(root)
  end

  test "a git read counts as activity for /server_info's idle_time" do
    root = fresh_root()
    Process.sleep(1100)
    assert idle_time() >= 1.0
    assert get("/api/git/commits?path=#{root}").status == 200
    assert idle_time() == 0.0
    File.rm_rf!(root)
  end

  defp idle_time do
    {:ok, info} = PyJSON.decode(get("/server_info").resp_body)
    Object.get(info, "idle_time")
  end

  defp fresh_root do
    tmp = Path.join(System.tmp_dir!(), "qa-git-#{Base.encode16(:crypto.strong_rand_bytes(6))}")
    File.mkdir_p!(tmp)
    root = ActorBox.Static.realpath(tmp)
    for {k, v} <- @git_env, do: System.put_env(k, v)
    System.put_env("HOME", Path.join(root, "home"))
    System.put_env("OH_PERSISTENCE_DIR", Path.join(root, ".openhands"))
    System.put_env("OPENHANDS_AGENT_SERVER_CONFIG_PATH", Path.join(root, "config.json"))

    config_path = Path.join(root, "config.json")
    File.write!(config_path, JSON.encode!(%{"session_api_keys" => [@session_key]}))

    env = %{
      "OH_CONVERSATIONS_PATH" => Path.join(root, "conversations"),
      "OH_WORKSPACE_ROOT" => root
    }

    ActorBox.Config.put(ActorBox.Config.load(env, config_path))
    root
  end

  defp replay(scenario) do
    root = fresh_root()

    for command <- Object.get(scenario, "setup") do
      {out, status} = System.cmd("sh", ["-c", command], cd: root, stderr_to_stdout: true)
      assert status == 0, "#{command}: #{out}"
    end

    for step <- Object.get(scenario, "steps") do
      path = resolve(Object.get(step, "path"), root)
      conn = get(path)
      {:ok, data} = PyJSON.decode(String.replace(conn.resp_body, root, "{root}"))
      expected = {Object.get(step, "status"), Object.get(step, "response")}

      assert {Object.get(step, "path"), conn.status, data} ==
               {Object.get(step, "path"), elem(expected, 0), elem(expected, 1)}
    end

    File.rm_rf!(root)
  end

  defp resolve(path, root) do
    path = String.replace(path, "{root}", root)

    Regex.replace(~r/\{sha:([^}]*)\}/, path, fn _, rev ->
      {sha, 0} = System.cmd("git", ["rev-parse", rev], cd: Path.join(root, "repo"))
      String.trim(sha)
    end)
  end

  defp get(path) do
    conn(:get, path)
    |> Plug.Conn.put_req_header("x-session-api-key", @session_key)
    |> ActorBox.Router.call([])
  end
end
