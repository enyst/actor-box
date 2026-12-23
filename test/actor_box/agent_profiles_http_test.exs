defmodule ActorBox.AgentProfilesHTTPTest do
  # test/fixtures/agent_profiles_http.json is the Python server's answers to
  # the agent-profile and meta-profile routes
  # (scripts/fixtures/gen_agent_profiles_http.py): each scenario's steps run
  # in order on a fresh persistence directory, and every status, content
  # type and body (key order included) must be the same here, as must every
  # file under the directory afterwards (content and mode) and every entry.
  #
  # Normalized on both sides, as the recorder does: every UUID becomes
  # `<id:N>` (in the order it first shows in an answer, then in the files
  # afterwards, in path order), Fernet tokens `<fernet:PLAINTEXT>`, the
  # clock default `agent_context.current_datetime` `<now>`, as is the `time`
  # of an auth_log.jsonl line, and a 500's
  # `error_id` `<error_id>`. `$PROFILE_ID(name)` in a step's path or body is
  # the id stored in `agent-profiles/<name>.json` when the step runs.
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import Plug.Test

  alias ActorBox.{Cipher, PyJSON}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Test.TokenSigner

  @fixture_path "test/fixtures/agent_profiles_http.json"
  @external_resource @fixture_path
  {:ok, fixture} = PyJSON.decode(File.read!(@fixture_path))
  @session_key Object.get(fixture, "session_key")
  @member %{"name" => "QA Member"}
  @uuid ~r/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/

  setup do
    previous = ActorBox.Config.current()
    previous_dir = System.get_env("OH_PERSISTENCE_DIR")

    on_exit(fn ->
      ActorBox.Config.put(previous)

      if previous_dir,
        do: System.put_env("OH_PERSISTENCE_DIR", previous_dir),
        else: System.delete_env("OH_PERSISTENCE_DIR")
    end)

    :ok
  end

  for scenario <- Object.get(fixture, "scenarios") do
    @scenario scenario
    test "the Python server's answers: #{Object.get(scenario, "name")}" do
      replay(@scenario)
    end
  end

  ## Deferred: the launch preview needs the conversation runtime

  describe "deferred" do
    setup do
      dir = fresh_dir()
      config(dir, %{"OH_SESSION_API_KEYS_0" => @session_key})
      %{dir: dir}
    end

    # Python builds the conversation's launch request (agent, tools, MCP
    # config, secrets) from a profile that loads; actor-box has no
    # conversation runtime yet. Its refusals are recorded and replayed.
    test "materializing a stored profile", %{dir: dir} do
      File.mkdir_p!(Path.join(dir, "agent-profiles"))

      File.write!(
        Path.join(dir, "agent-profiles/qa.json"),
        ~s({"name": "qa", "llm_profile_ref": "qa-llm"})
      )

      conn = call(:post, "/api/agent-profiles/qa/materialize", nil)
      assert conn.status == 501, conn.resp_body
      assert conn.resp_body =~ "launch"
    end

    test "materializing a valid draft" do
      conn =
        call(
          :post,
          "/api/agent-profiles/qa/materialize",
          ~s({"profile": {"llm_profile_ref": "qa-llm"}})
        )

      assert conn.status == 501, conn.resp_body
      assert conn.resp_body =~ "launch"
    end
  end

  defp call(method, path, body) do
    conn = conn(method, path, body)

    conn =
      if body, do: Plug.Conn.put_req_header(conn, "content-type", "application/json"), else: conn

    conn
    |> Plug.Conn.put_req_header("x-session-api-key", @session_key)
    |> ActorBox.Router.call([])
  end

  defp fresh_dir do
    dir =
      Path.join(System.tmp_dir!(), "actor-box-f21-#{Base.encode16(:crypto.strong_rand_bytes(6))}")

    File.mkdir_p!(dir)
    System.put_env("OH_PERSISTENCE_DIR", dir)
    dir
  end

  defp config(dir, env), do: ActorBox.Config.put(ActorBox.Config.load(env, dir <> "-config.json"))

  ## Replay

  defp replay(scenario) do
    dir = fresh_dir()

    for {name, content} <- Object.get(scenario, "files").pairs do
      File.mkdir_p!(Path.dirname(Path.join(dir, name)))
      File.write!(Path.join(dir, name), content)
      File.chmod!(Path.join(dir, name), 0o600)
    end

    config = Object.get(scenario, "config")
    secret = Object.get(config, "secret_key")
    signer = TokenSigner.new_key("qa-kid")

    env =
      %{}
      |> put_if(Object.get(config, "session_key"), "OH_SESSION_API_KEYS_0", @session_key)
      |> put_if(secret, "OH_SECRET_KEY", secret)
      |> Map.merge(jwt_env(Object.get(config, "jwt"), signer))

    config(dir, env)
    cipher = if secret, do: Cipher.new(secret, [])

    ids =
      Enum.reduce(Object.get(scenario, "steps"), [], fn step, ids ->
        conn = request(step, dir, cipher, signer)
        name = Object.get(step, "name")

        assert conn.status == Object.get(step, "status"),
               "#{name}: status #{conn.status} #{String.slice(conn.resp_body, 0, 3000)}"

        assert content_type(conn) == Object.get(step, "content_type"), "#{name}: content type"

        ids = learn(ids, conn.resp_body)

        assert answer(conn.resp_body, cipher, ids) == Object.get(step, "response"),
               "#{name}: body #{conn.resp_body}"

        ids
      end)

    entries =
      Path.wildcard(Path.join(dir, "**"), match_dot: true)
      |> Enum.map(fn p -> Path.relative_to(p, dir) <> if(File.dir?(p), do: "/", else: "") end)
      |> Enum.sort()

    assert entries == Object.get(scenario, "entries"), "entries of the persistence directory"

    files = for e <- entries, not String.ends_with?(e, "/"), do: e
    assert files == Object.keys(Object.get(scenario, "after")), "files afterwards"

    ids = Enum.reduce(files, ids, fn f, acc -> learn(acc, File.read!(Path.join(dir, f))) end)

    for {name, expected} <- Object.get(scenario, "after").pairs do
      file = Path.join(dir, name)
      %File.Stat{mode: mode} = File.stat!(file)

      assert "0o" <> Integer.to_string(Bitwise.band(mode, 0o777), 8) ==
               Object.get(expected, "mode"),
             "#{name}: mode"

      assert %Object{
               pairs: [
                 {"mode", Object.get(expected, "mode")}
                 | answer(File.read!(file), cipher, ids).pairs
               ]
             } == expected,
             "#{name} afterwards: #{File.read!(file)}"
    end
  end

  defp learn(ids, text) do
    found = Regex.scan(@uuid, text) |> List.flatten()
    Enum.reduce(found, ids, fn id, acc -> if id in acc, do: acc, else: acc ++ [id] end)
  end

  defp put_if(env, value, _key, _v) when value in [nil, false], do: env
  defp put_if(env, _value, key, v), do: Map.put(env, key, v)

  defp jwt_env(true, signer) do
    %{
      "OH_AUTH_PUBLIC_KEYS_0_KID" => signer.kid,
      "OH_AUTH_PUBLIC_KEYS_0_PUBLIC_KEY" => signer.pem,
      "OH_AUTH_PUBLIC_KEYS_0_ISSUER" => "https://canvas.test",
      "OH_AUTH_PUBLIC_KEYS_0_AUDIENCE" => "agent-server"
    }
  end

  defp jwt_env(_, _signer), do: %{}

  defp profile_ids(text, dir) do
    Regex.replace(~r/\$PROFILE_ID\(([^)]*)\)/, text, fn _, name ->
      {:ok, data} = PyJSON.decode(File.read!(Path.join(dir, "agent-profiles/#{name}.json")))

      case Object.get(data, "id") do
        id when is_binary(id) -> id
        id -> PyJSON.encode!(id)
      end
    end)
  end

  defp request(step, dir, cipher, signer) do
    body =
      case Object.get(step, "body") do
        nil ->
          nil

        text ->
          text = profile_ids(text, dir)

          Regex.replace(~r/\$TOKEN\(([^)]*)\)/, text, fn _, plain ->
            Cipher.encrypt(cipher, plain)
          end)
      end

    headers =
      Object.get(step, "headers", %Object{}).pairs
      |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)

    headers =
      headers ++
        case Object.get(step, "auth", "key") do
          "key" ->
            [{"x-session-api-key", @session_key}]

          "bad" ->
            [{"x-session-api-key", "qa-f21-wrong-key"}]

          "none" ->
            []

          "write" ->
            [
              {"authorization",
               "Bearer " <> TokenSigner.sign(signer, Map.put(@member, "scope", "api"))}
            ]

          "read" ->
            [
              {"authorization",
               "Bearer " <> TokenSigner.sign(signer, Map.put(@member, "scope", "api:read"))}
            ]
        end

    headers = if body, do: [{"content-type", "application/json"} | headers], else: headers
    method = Object.get(step, "method") |> String.downcase() |> String.to_atom()
    path = profile_ids(Object.get(step, "path"), dir)

    headers
    |> Enum.reduce(conn(method, path, body), fn {k, v}, c ->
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

  # As the recorder normalizes, then {"json": value} or {"text": text}.
  defp answer(text, cipher, ids) do
    text =
      Regex.replace(~r/gAAAAA[A-Za-z0-9_=-]+/, text, fn token ->
        case cipher && Cipher.decrypt(cipher, token) do
          nil -> token
          {:ok, plain} -> "<fernet:#{plain}>"
          :error -> "<fernet:undecryptable>"
        end
      end)

    text =
      Regex.replace(
        ~r/"current_datetime": ?"[0-9T:.+-]+(Z)?"/,
        text,
        ~s("current_datetime":"<now>")
      )

    text = Regex.replace(~r/"time":"[0-9T:.+-]+"/, text, ~s("time":"<now>"))

    text =
      ids
      |> Enum.with_index(1)
      |> Enum.reduce(text, fn {id, n}, acc -> String.replace(acc, id, "<id:#{n}>") end)

    case ActorBox.PyErrors.json_loads(text) do
      {:ok, %Object{} = value} ->
        value =
          if Object.has_key?(value, "error_id"),
            do: Object.put(value, "error_id", "<error_id>"),
            else: value

        PyJSON.object(json: value)

      {:ok, value} ->
        PyJSON.object(json: value)

      {:error, _} ->
        PyJSON.object(text: text)
    end
  end
end
