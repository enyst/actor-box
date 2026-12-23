defmodule ActorBox.ConversationsHTTPTest do
  # test/fixtures/conversations_http.json is the Python server's answers to
  # the conversation read routes (scripts/fixtures/gen_conversations_http.py).
  # Each scenario's conversations directory, as a Python server left it
  # (every file's bytes, mode and mtime, folders, symlinks), is laid down
  # here; then a fresh catalog scans it and each step must get the same
  # status, content type and body, key order included.
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import Plug.Test

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Test.TokenSigner

  @fixture_path "test/fixtures/conversations_http.json"
  @external_resource @fixture_path
  {:ok, fixture} = PyJSON.decode(File.read!(@fixture_path))
  @session_key Object.get(fixture, "session_key")
  @secret_key Object.get(fixture, "secret_key")
  @scenarios Object.get(fixture, "scenarios")

  setup do
    previous = ActorBox.Config.current()
    on_exit(fn -> ActorBox.Config.put(previous) end)
    :ok
  end

  for scenario <- Object.get(fixture, "scenarios") do
    @scenario scenario
    test "the Python server's answers: #{Object.get(scenario, "name")}" do
      replay(@scenario)
    end
  end

  test "a status filter sees a state changed on disk; metadata is read once" do
    root = lay_down(Object.get(scenario("a stored catalog"), "store"))
    ids = Object.get(scenario("a stored catalog"), "ids")
    configure(root, PyJSON.object(session_key: true))

    assert {200, 1} = get_json("/api/conversations/count?status=finished")

    dir = Path.join([root, "conversations", Object.get(ids, "plain")])
    state = Path.join(dir, "base_state.json")
    File.write!(state, String.replace(File.read!(state), ~s("idle"), ~s("finished")))
    File.touch!(state, 1_900_000_000)
    meta = Path.join(dir, "meta.json")
    File.write!(meta, String.replace(File.read!(meta), ~s("title":null), ~s("title":"New")))

    assert {200, 2} = get_json("/api/conversations/count?status=finished")
    {200, info} = get_json("/api/conversations/#{Object.get(ids, "plain")}")
    assert Object.get(info, "execution_status") == "finished"
    assert Object.get(info, "title") == nil
  end

  test "a same-size rewrite within the same second still refreshes the state" do
    root = lay_down(Object.get(scenario("a stored catalog"), "store"))
    id = Object.get(Object.get(scenario("a stored catalog"), "ids"), "plain")
    configure(root, PyJSON.object(session_key: true))
    state = Path.join([root, "conversations", id, "base_state.json"])

    rewrite = fn from, to ->
      raw = File.read!(state)
      assert raw =~ ~s("#{from}") or from == "idle"

      raw =
        if from == "idle" and not String.contains?(raw, ~s("execution_status")),
          do: String.replace(raw, "{", ~s({"execution_status":"#{to}",), global: false),
          else:
            String.replace(raw, ~s("execution_status":"#{from}"), ~s("execution_status":"#{to}"))

      File.write!(state, raw)
      File.touch!(state, 1_900_000_000)
    end

    {200, stuck} = get_json("/api/conversations/count?status=stuck")
    {200, errors} = get_json("/api/conversations/count?status=error")

    rewrite.("idle", "error")
    {200, info} = get_json("/api/conversations/#{id}")
    assert Object.get(info, "execution_status") == "error"
    assert {200, errors + 1} == get_json("/api/conversations/count?status=error")
    size = File.stat!(state).size

    rewrite.("error", "stuck")
    assert File.stat!(state).size == size

    {200, info} = get_json("/api/conversations/#{id}")
    assert Object.get(info, "execution_status") == "stuck"
    {200, [batch]} = get_json("/api/conversations?ids=#{id}")
    assert Object.get(batch, "execution_status") == "stuck"
    assert {200, stuck + 1} == get_json("/api/conversations/count?status=stuck")
    assert {200, errors} == get_json("/api/conversations/count?status=error")
    {200, page} = get_json("/api/conversations/search?status=stuck&limit=100")

    assert id in Enum.map(
             Object.get(page, "items"),
             &String.replace(Object.get(&1, "id"), "-", "")
           )
  end

  # The Python server and actor-box answer the same requests on the same
  # directory, laid down here. Runs when ACTOR_BOX_PYTHON names the agent
  # server's interpreter:
  #   ACTOR_BOX_PYTHON=$AGENT_SERVER/.venv/bin/python mix test --only python
  for name <- ["a stored catalog", "damaged entries"] do
    @name name
    @tag :python
    test "live: the Python server reads the same directory alike: #{name}" do
      python = System.fetch_env!("ACTOR_BOX_PYTHON")
      scenario = scenario(@name)
      root = lay_down(Object.get(scenario, "store"))
      configure(root, PyJSON.object(session_key: true))

      paths =
        for step <- Object.get(scenario, "steps"),
            Object.get(step, "auth", "key") == "key",
            do: Object.get(step, "path")

      ours = Enum.map(paths, &get_raw/1)

      input = Path.join(root, "paths.json")
      File.write!(input, PyJSON.encode!(paths))

      {out, 0} =
        System.cmd(
          "sh",
          [
            "-c",
            ~s("$0" -I "$1" "$2" < "$3" 2>/dev/null),
            python,
            Path.expand("scripts/fixtures/check_conversations_reads.py"),
            Path.join(root, "conversations"),
            input
          ],
          cd: System.tmp_dir!(),
          env: [{"OPENHANDS_SUPPRESS_BANNER", "1"}],
          stderr_to_stdout: false
        )

      {:ok, theirs} = out |> String.split("\n", trim: true) |> List.last() |> PyJSON.decode()

      for {{path, {status, body}}, answer} <- Enum.zip(Enum.zip(paths, ours), theirs) do
        assert status == Object.get(answer, "status"), path

        assert PyJSON.decode(body) == PyJSON.decode(Object.get(answer, "body")),
               "#{path}\n#{diff(Object.get(answer, "body"), body)}"
      end
    end
  end

  defp scenario(name), do: Enum.find(@scenarios, &(Object.get(&1, "name") == name))

  defp replay(scenario) do
    root = lay_down(Object.get(scenario, "store"))
    signer = configure(root, Object.get(scenario, "config"))

    for step <- Object.get(scenario, "steps") do
      conn = request(step, signer)
      name = Object.get(step, "name")

      assert conn.status == Object.get(step, "status"),
             "#{name}: status #{conn.status} #{conn.resp_body}"

      assert content_type(conn) == Object.get(step, "content_type"), "#{name}: content type"

      expected = Object.get(step, "response")
      actual = answer(conn.resp_body)

      assert actual == expected,
             "#{name}: body differs\n#{diff(PyJSON.encode!(expected), PyJSON.encode!(actual))}"
    end
  end

  defp lay_down(store) do
    root =
      Path.join(
        System.tmp_dir!(),
        "actor-box-conv-#{Base.encode16(:crypto.strong_rand_bytes(6))}"
      )

    dir = Path.join(root, "conversations")
    File.mkdir_p!(dir)

    for {name, _} <- Object.get(store, "dirs").pairs, do: File.mkdir_p!(Path.join(dir, name))

    for {name, file} <- Object.get(store, "files").pairs do
      path = Path.join(dir, name)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, Object.get(file, "text"))
      "0o" <> mode = Object.get(file, "mode")
      File.chmod!(path, String.to_integer(mode, 8))
    end

    for {name, target} <- Object.get(store, "links").pairs,
        do: File.ln_s!(target, Path.join(dir, name))

    for {name, file} <- Object.get(store, "files").pairs,
        do: File.touch!(Path.join(dir, name), Object.get(file, "mtime"))

    store
    |> Object.get("dirs")
    |> Map.get(:pairs)
    |> Enum.sort_by(fn {name, _} -> -length(Path.split(name)) end)
    |> Enum.each(fn {name, mtime} -> File.touch!(Path.join(dir, name), mtime) end)

    File.touch!(dir, Object.get(store, "root_mtime"))
    root
  end

  defp configure(root, config) do
    signer = TokenSigner.new_key("qa-kid")
    jwt? = Object.get(config, "jwt") == true

    env =
      %{"OH_CONVERSATIONS_PATH" => Path.join(root, "conversations")}
      |> Map.merge(
        if Object.get(config, "session_key", true) and not jwt?,
          do: %{"OH_SESSION_API_KEYS_0" => @session_key},
          else: %{}
      )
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
    signer
  end

  defp get_raw(path) do
    conn =
      conn(:get, path)
      |> Plug.Conn.put_req_header("x-session-api-key", @session_key)
      |> ActorBox.Router.call([])

    {conn.status, conn.resp_body}
  end

  defp get_json(path) do
    conn =
      conn(:get, path)
      |> Plug.Conn.put_req_header("x-session-api-key", @session_key)
      |> ActorBox.Router.call([])

    {:ok, body} = PyJSON.decode(conn.resp_body)
    {conn.status, body}
  end

  defp request(step, signer) do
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

    headers
    |> Enum.reduce(conn(method, Object.get(step, "path")), fn {k, v}, c ->
      Plug.Conn.put_req_header(c, k, v)
    end)
    |> ActorBox.Router.call([])
  end

  defp content_type(conn) do
    case Plug.Conn.get_resp_header(conn, "content-type") do
      [value] -> value
      [] -> nil
    end
  end

  defp answer(text) do
    case PyJSON.decode(text) do
      {:ok, value} -> PyJSON.object(json: value)
      {:error, _} -> PyJSON.object(text: text)
    end
  end

  # Where two long JSON texts first differ, with some context.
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
