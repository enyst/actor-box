defmodule ActorBox.ProfilesHTTPTest do
  # test/fixtures/profiles_http.json is the Python server's answers to the
  # LLM profile, LLM catalog, subscription and provider-connection routes
  # (scripts/fixtures/gen_profiles_http.py): each scenario's steps run in
  # order on a fresh persistence directory, and every status, content type
  # and body (key order included) must be the same here, as must every file
  # under the directory afterwards (content and mode) and every entry.
  #
  # Normalized on both sides, as the recorder does: Fernet tokens become
  # `<fernet:PLAINTEXT>` (`<fernet:truncated>` where pydantic's report cut
  # one short), minted connection ids `<conn:N>`, `created_at` and
  # `updated_at` within a day of now `<now>`, as is the `time` of an
  # auth_log.jsonl line, the clock default
  # `agent_context.current_datetime` `<now>`, and a 500's `error_id`
  # `<error_id>`. A `summary` step compares a model list by length, first
  # entries and SHA-256.
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import Plug.Test

  alias ActorBox.{Cipher, PyJSON}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Test.TokenSigner

  @fixture_path "test/fixtures/profiles_http.json"
  @external_resource @fixture_path
  {:ok, fixture} = PyJSON.decode(File.read!(@fixture_path))
  @session_key Object.get(fixture, "session_key")
  # The recorder's token claims that show in auth_log.jsonl.
  @member %{"name" => "QA Member"}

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

  ## Deferred: what needs a live provider or auth.openai.com

  describe "deferred" do
    setup do
      dir = fresh_dir()
      config(dir, %{"OH_SESSION_API_KEYS_0" => @session_key})
      %{dir: dir}
    end

    # Python sends a one-token completion to the provider and answers
    # valid true or false; actor-box has no LLM client yet.
    test "validating a draft against its provider" do
      conn = call(:post, "/api/profiles/qa/validate", ~s({"llm": {"model": "openai/qa"}}))
      assert conn.status == 501
      assert conn.resp_body =~ "needs a live provider"
    end

    # Starting a device login asks auth.openai.com for a code.
    test "starting a ChatGPT device login" do
      conn = call(:post, "/api/llm/subscription/openai/device/start", nil)
      assert conn.status == 501
      assert conn.resp_body =~ "auth.openai.com"
    end

    # An expired login is refreshed at auth.openai.com before the status
    # answers.
    test "the status of an expired login", %{dir: dir} do
      write_login(dir, System.os_time(:millisecond) - 1000)
      conn = call(:get, "/api/llm/subscription/openai/status", nil)
      assert conn.status == 501
      assert conn.resp_body =~ "refreshing"
    end

    # With a stored login, Python builds a runtime LLM on the ChatGPT
    # backend for a subscription profile.
    test "a subscription profile with a stored login", %{dir: dir} do
      write_login(dir, 4_102_444_800_000)
      File.mkdir_p!(Path.join(dir, "profiles"))

      File.write!(
        Path.join(dir, "profiles/qa-sub.json"),
        ~s({"model": "openai/gpt-5.5", "auth_type": "subscription"})
      )

      for {method, path, body} <- [
            {:get, "/api/profiles/qa-sub", nil},
            {:post, "/api/profiles/qa-sub/activate", nil},
            {:post, "/api/profiles/qa/validate",
             ~s({"llm": {"model": "openai/gpt-5.5", "auth_type": "subscription"}})}
          ] do
        conn = call(method, path, body)
        assert conn.status == 501, "#{path}: #{conn.resp_body}"
        assert conn.resp_body =~ "subscription login"
      end
    end
  end

  # Python, with the agent-profile folder made unwritable before a rename:
  # 500 with the OSError, the LLM file already moved, the agent profile still
  # citing the old name, and the active pointer left alone. A read-only mode
  # does it for an ordinary user; root needs the immutable flag (chattr +i).
  # The probe decides at compile time, so a runner that can do neither skips
  # the test instead of passing it.
  probe = Path.join(System.tmp_dir!(), "actor-box-probe-#{System.unique_integer([:positive])}")
  File.mkdir_p!(probe)

  unwritable? = fn ->
    case File.write(Path.join(probe, "x"), "") do
      :ok ->
        File.rm(Path.join(probe, "x"))
        false

      {:error, _} ->
        true
    end
  end

  File.chmod!(probe, 0o555)
  read_only? = unwritable?.()
  File.chmod!(probe, 0o755)

  immutable? =
    not read_only? and System.find_executable("chattr") != nil and
      match?({_, 0}, System.cmd("chattr", ["+i", probe], stderr_to_stdout: true)) and
      unwritable?.()

  if immutable?, do: System.cmd("chattr", ["-i", probe])
  File.rm_rf!(probe)

  lock_out =
    cond do
      read_only? -> :chmod
      immutable? -> :chattr
      true -> nil
    end

  @lock_out lock_out

  describe "a rename whose citation rewrite fails" do
    setup do
      dir = fresh_dir()

      config(dir, %{
        "OH_SESSION_API_KEYS_0" => @session_key,
        "OH_SECRET_KEY" => String.duplicate("x", 32)
      })

      %{dir: dir}
    end

    if @lock_out == nil,
      do: @tag(skip: "this runner can make no folder unwritable (root without chattr +i)")

    test "answers 500 and leaves the pointer", %{dir: dir} do
      assert call(:post, "/api/profiles/qa-llm", ~s({"llm": {"model": "openai/qa"}})).status ==
               201

      assert call(:post, "/api/agent-profiles/qa-agent", ~s({"llm_profile_ref": "qa-llm"})).status ==
               201

      assert call(:post, "/api/profiles/qa-llm/activate", nil).status == 200
      agents = Path.join(dir, "agent-profiles")
      lock_out(agents, true)

      try do
        conn = call(:post, "/api/profiles/qa-llm/rename", ~s({"new_name": "qa-new"}))
        assert conn.status == 500
        body = JSON.decode!(conn.resp_body)
        assert body["detail"] == "Internal Server Error"

        # The temporary file's path as Python's repr quotes it, its random
        # basename left open.
        path =
          Path.join(agents, "tmpQAQA.tmp")
          |> ActorBox.Settings.Validators.py_repr()
          |> Regex.escape()
          |> String.replace("tmpQAQA\\.tmp", "tmp[a-z0-9]+\\.tmp")

        assert body["exception"] =~
                 Regex.compile!(
                   "^\\[Errno (1|13)\\] (Operation not permitted|Permission denied): #{path}$"
                 )
      after
        lock_out(agents, false)
      end

      assert File.ls!(Path.join(dir, "profiles")) |> Enum.sort() == [
               ".profiles.lock",
               "qa-new.json"
             ]

      assert JSON.decode!(File.read!(Path.join(agents, "qa-agent.json")))["llm_profile_ref"] ==
               "qa-llm"

      settings = JSON.decode!(call(:get, "/api/settings", nil).resp_body)
      assert settings["active_profile"] == "qa-llm"
    end
  end

  test "an OSError names its paths as Python's repr does" do
    # A path with an apostrophe is double-quoted, as `repr` quotes it.
    path = "/tmp/qa'dir/tmpabc.tmp"
    quoted = ActorBox.Settings.Validators.py_repr(path)

    assert ActorBox.PyErrors.os_error(:eperm, quoted) ==
             ~s([Errno 1] Operation not permitted: "/tmp/qa'dir/tmpabc.tmp")

    assert ActorBox.PyErrors.os_error(:eacces, quoted <> " -> " <> quoted) ==
             ~s([Errno 13] Permission denied: "#{path}" -> "#{path}")
  end

  defp lock_out(dir, on?) do
    case @lock_out do
      :chmod -> File.chmod!(dir, if(on?, do: 0o555, else: 0o755))
      :chattr -> {_, 0} = System.cmd("chattr", [if(on?, do: "+i", else: "-i"), dir])
      nil -> :ok
    end
  end

  defp write_login(dir, expires_at) do
    File.mkdir_p!(Path.join(dir, "auth"))

    File.write!(
      Path.join(dir, "auth/openai_oauth.json"),
      ~s({"type": "oauth", "vendor": "openai", "access_token": "a", "refresh_token": "r", "expires_at": #{expires_at}})
    )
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
      Path.join(System.tmp_dir!(), "actor-box-f20-#{Base.encode16(:crypto.strong_rand_bytes(6))}")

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
    previous = Object.get(config, "previous_secret_keys", [])
    signer = TokenSigner.new_key("qa-kid")

    env =
      %{}
      |> put_if(Object.get(config, "session_key"), "OH_SESSION_API_KEYS_0", @session_key)
      |> put_if(secret, "OH_SECRET_KEY", secret)
      |> Map.merge(
        previous
        |> Enum.with_index()
        |> Map.new(fn {key, i} -> {"OH_PREVIOUS_SECRET_KEYS_#{i}", key} end)
      )
      |> Map.merge(jwt_env(Object.get(config, "jwt"), signer))

    config(dir, env)
    cipher = if secret, do: Cipher.new(secret, previous)

    # With previous keys, Python re-encrypts the settings and secrets stores
    # at start (reencrypt_stale_stores), taking both locks. actor-box does
    # not run that start-up pass yet (settings family): its lock files are
    # made here so the directory listings can be compared.
    if previous != [] do
      for lock <- [".settings.lock", ".secrets.lock"] do
        File.write!(Path.join(dir, lock), "")
        File.chmod!(Path.join(dir, lock), 0o600)
      end
    end

    ids =
      Enum.reduce(Object.get(scenario, "steps"), [], fn step, ids ->
        conn = request(step, cipher, signer, ids)
        name = Object.get(step, "name")

        assert conn.status == Object.get(step, "status"),
               "#{name}: status #{conn.status} #{String.slice(conn.resp_body, 0, 2000)}"

        assert content_type(conn) == Object.get(step, "content_type"), "#{name}: content type"

        ids =
          if Object.get(step, "method") == "POST" and
               Object.get(step, "path") == "/api/llm/provider-connections",
             do: learn(ids, conn.resp_body),
             else: ids

        expected = Object.get(step, "response")

        if Object.has_key?(expected, "summary") do
          assert summary(conn.resp_body) == Object.get(expected, "summary"), "#{name}: summary"
        else
          assert answer(conn.resp_body, cipher, ids) == expected,
                 "#{name}: body #{conn.resp_body}"
        end

        ids
      end)

    entries =
      Path.wildcard(Path.join(dir, "**"), match_dot: true)
      |> Enum.map(fn p -> Path.relative_to(p, dir) <> if(File.dir?(p), do: "/", else: "") end)
      |> Enum.sort()

    assert entries == Object.get(scenario, "entries"), "entries of the persistence directory"

    files = for e <- entries, not String.ends_with?(e, "/"), do: e
    assert files == Object.keys(Object.get(scenario, "after")), "files afterwards"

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

  defp learn(ids, body) do
    found = Regex.scan(~r/\b[0-9a-f]{32}\b/, body) |> List.flatten()
    Enum.reduce(found, ids, fn id, acc -> if id in acc, do: acc, else: acc ++ [id] end)
  end

  defp summary(body) do
    {:ok, value} = PyJSON.decode(body)
    models = Object.get(value, "models")

    PyJSON.object(
      count: length(models),
      first: Enum.take(models, 3),
      sha256: Base.encode16(:crypto.hash(:sha256, Enum.join(models, "\n")), case: :lower)
    )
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

  defp substitute(text, ids) do
    ids
    |> Enum.with_index(1)
    |> Enum.reduce(text, fn {id, n}, acc -> String.replace(acc, "$CONN(#{n})", id) end)
  end

  defp request(step, cipher, signer, ids) do
    body =
      case Object.get(step, "body") do
        nil ->
          nil

        text ->
          text = substitute(text, ids)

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
            [{"x-session-api-key", "qa-f20-wrong-key"}]

          "none" ->
            []

          "write" ->
            [{"authorization", "Bearer " <> TokenSigner.sign(signer, @member)}]

          "read" ->
            [
              {"authorization",
               "Bearer " <> TokenSigner.sign(signer, Map.put(@member, "scope", "api:read"))}
            ]
        end

    headers = if body, do: [{"content-type", "application/json"} | headers], else: headers
    method = Object.get(step, "method") |> String.downcase() |> String.to_atom()

    headers
    |> Enum.reduce(conn(method, substitute(Object.get(step, "path"), ids), body), fn {k, v}, c ->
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
      Regex.replace(~r/gAAAAA[A-Za-z0-9_=-]*\.\.\.[A-Za-z0-9_=-]*/, text, "<fernet:truncated>")

    text =
      Regex.replace(~r/gAAAAA[A-Za-z0-9_=-]+/, text, fn token ->
        case cipher && Cipher.decrypt(cipher, token) do
          nil -> token
          {:ok, plain} -> "<fernet:#{plain}>"
          :error -> "<fernet:undecryptable>"
        end
      end)

    text =
      Regex.replace(~r/"current_datetime": ?"[0-9T:.-]+Z"/, text, ~s("current_datetime":"<now>"))

    text = Regex.replace(~r/"time":"[0-9T:.+-]+"/, text, ~s("time":"<now>"))
    now = System.os_time(:second)

    text =
      Regex.replace(~r/"(created_at|updated_at)": ?([0-9]+)/, text, fn whole, key, value ->
        if abs(String.to_integer(value) - now) < 86_400,
          do: ~s("#{key}": "<now>"),
          else: whole
      end)

    text =
      ids
      |> Enum.with_index(1)
      |> Enum.reduce(text, fn {id, n}, acc -> String.replace(acc, id, "<conn:#{n}>") end)

    # json.loads: a byte-order mark is not JSON.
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
