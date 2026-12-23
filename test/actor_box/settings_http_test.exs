defmodule ActorBox.SettingsHTTPTest do
  # test/fixtures/settings_http.json is the Python server's answers to the
  # settings and secrets routes (scripts/fixtures/gen_settings_http.py): each
  # scenario's steps run in order on a fresh persistence directory, and every
  # status, content type and body (key order included) must be the same here,
  # as must settings.json and secrets.json afterwards.
  #
  # Normalized on both sides, as the recorder does: Fernet tokens (random IV
  # and time) become `<fernet:PLAINTEXT>`, the clock default
  # `agent_context.current_datetime` becomes `<now>`, and a 500's random
  # `error_id` becomes `<error_id>`.
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import Plug.Test

  alias ActorBox.{Cipher, PyJSON}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Test.TokenSigner

  @fixture_path "test/fixtures/settings_http.json"
  @external_resource @fixture_path
  {:ok, fixture} = PyJSON.decode(File.read!(@fixture_path))
  @session_key Object.get(fixture, "session_key")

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

  # A stored profile that carries the id is where Python goes on to load it;
  # actor-box answers 501 there until the agent-profile store is ported. The
  # match is on `str(data.get("id"))`, so a stored 7 matches "7" in the
  # secrets query.
  test "an agent profile id that a stored profile carries is deferred" do
    dir =
      Path.join(System.tmp_dir!(), "actor-box-f18-#{Base.encode16(:crypto.strong_rand_bytes(6))}")

    profiles = Path.join(dir, "agent-profiles")
    File.mkdir_p!(profiles)
    other = "5d1f0b7e-2c3a-4e8b-9f6d-7a1b2c3d4e5f"
    File.write!(Path.join(profiles, "qa-other.json"), ~s({"id": "#{other}"}))
    File.write!(Path.join(profiles, "qa-number.json"), ~s({"id": 7}))
    System.put_env("OH_PERSISTENCE_DIR", dir)

    ActorBox.Config.put(
      ActorBox.Config.load(%{"OH_SESSION_API_KEYS_0" => @session_key}, dir <> "-config.json")
    )

    signer = TokenSigner.new_key("qa-kid")

    for id <- [other, "7"] do
      patch =
        PyJSON.object(
          name: "match",
          method: "PATCH",
          path: "/api/settings",
          body: PyJSON.encode!(PyJSON.object(active_agent_profile_id: id))
        )

      list =
        PyJSON.object(
          name: "match",
          method: "GET",
          path: "/api/settings/secrets?agent_profile_id=#{id}"
        )

      # The PATCH body only takes a UUID; the secrets query takes any text.
      steps = if id == other, do: [patch, list], else: [list]

      for step <- steps do
        conn = request(step, nil, signer)
        assert conn.status == 501, "#{id}: #{conn.status} #{conn.resp_body}"
        assert conn.resp_body =~ "agent profiles"
      end
    end
  end

  defp replay(scenario) do
    dir =
      Path.join(System.tmp_dir!(), "actor-box-f18-#{Base.encode16(:crypto.strong_rand_bytes(6))}")

    File.mkdir_p!(dir)
    System.put_env("OH_PERSISTENCE_DIR", dir)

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

    path = dir <> "-config.json"
    ActorBox.Config.put(ActorBox.Config.load(env, path))
    cipher = if secret, do: Cipher.new(secret)

    for step <- Object.get(scenario, "steps") do
      conn = request(step, cipher, signer)
      name = Object.get(step, "name")

      assert conn.status == Object.get(step, "status"), "#{name}: status #{conn.status}"

      assert content_type(conn) == Object.get(step, "content_type"),
             "#{name}: content type"

      case Object.get(step, "body_file") do
        nil ->
          assert answer(conn.resp_body, cipher) == Object.get(step, "response"),
                 "#{name}: body #{conn.resp_body}"

        file ->
          assert conn.resp_body == File.read!(file), "#{name}: body differs from #{file}"
      end
    end

    entries =
      Path.wildcard(Path.join(dir, "**"), match_dot: true)
      |> Enum.map(fn p ->
        Path.relative_to(p, dir) <> if(File.dir?(p), do: "/", else: "")
      end)
      |> Enum.sort()

    assert entries == Object.get(scenario, "entries"), "entries of the persistence directory"

    for {name, expected} <- Object.get(scenario, "after").pairs do
      file = Path.join(dir, name)

      if expected == nil do
        refute File.exists?(file), "#{name} should not exist"
      else
        %File.Stat{mode: mode} = File.stat!(file)

        assert "0o" <> Integer.to_string(Bitwise.band(mode, 0o777), 8) ==
                 Object.get(expected, "mode")

        assert %Object{
                 pairs: [
                   {"mode", Object.get(expected, "mode")} | answer(File.read!(file), cipher).pairs
                 ]
               } ==
                 expected,
               "#{name} afterwards: #{File.read!(file)}"
      end
    end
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

  defp request(step, cipher, signer) do
    body =
      case Object.get(step, "body") do
        nil ->
          nil

        text ->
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
            [{"x-session-api-key", "qa-f18-wrong-key"}]

          "none" ->
            []

          "write" ->
            [{"authorization", "Bearer " <> TokenSigner.sign(signer)}]

          "read" ->
            [{"authorization", "Bearer " <> TokenSigner.sign(signer, %{"scope" => "api:read"})}]
        end

    headers = if body, do: [{"content-type", "application/json"} | headers], else: headers
    method = Object.get(step, "method") |> String.downcase() |> String.to_atom()

    headers
    |> Enum.reduce(conn(method, Object.get(step, "path"), body), fn {k, v}, c ->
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

  # As the recorder normalizes: tokens decrypted, the clock scrubbed, then
  # {"json": value} or {"text": text}.
  defp answer(text, cipher) do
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

    case PyJSON.decode(text) do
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
