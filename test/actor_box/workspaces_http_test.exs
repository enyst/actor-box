defmodule ActorBox.WorkspacesHTTPTest do
  # test/fixtures/workspaces_http.json is the Python server's answers to the
  # workspaces routes (scripts/fixtures/gen_workspaces_http.py): each
  # scenario's steps run in order on a fresh persistence directory, and every
  # status, content type and body (key order included) must be the same here,
  # as must workspaces.json afterwards (mode and exact bytes) and every entry
  # of the directory. A 500's random `error_id` becomes `<error_id>`.
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import Plug.Test

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Test.TokenSigner

  @fixture_path "test/fixtures/workspaces_http.json"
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

  test "without OH_PERSISTENCE_DIR the store sits next to the conversations directory" do
    System.delete_env("OH_PERSISTENCE_DIR")
    config = %ActorBox.Config{extra: %{"conversations_path" => "/qa/ws/conversations/"}}
    assert ActorBox.Workspaces.Store.default_dir(config) == "/qa/ws/.openhands"

    assert ActorBox.Workspaces.Store.default_dir(%ActorBox.Config{}) ==
             Path.expand("workspace/.openhands")
  end

  # `str(Path(s).parent / ".openhands")` from Python 3.13's pathlib.
  @py_siblings [
    {"/", "/.openhands"},
    {"~/demo/conversations", "~/demo/.openhands"},
    {"workspace/conversations", "workspace/.openhands"},
    {"conversations", ".openhands"},
    {"", ".openhands"},
    {"/a/b/", "/a/.openhands"},
    {"a//b/./c", "a/b/.openhands"},
    {"//x/y", "//x/.openhands"},
    {"///x/y", "/x/.openhands"},
    {"..", ".openhands"},
    {"../c", "../.openhands"},
    {"./", ".openhands"}
  ]

  test "the store's directory follows pathlib's parent, with no ~ expansion" do
    for {input, expected} <- @py_siblings do
      assert ActorBox.Workspaces.Store.py_sibling(input, ".openhands") == expected,
             "Path(#{inspect(input)}).parent"
    end

    System.delete_env("OH_PERSISTENCE_DIR")
    root = %ActorBox.Config{extra: %{"conversations_path" => "/"}}
    assert ActorBox.Workspaces.Store.default_dir(root) == "/.openhands"

    tilde = %ActorBox.Config{extra: %{"conversations_path" => "~/demo/conversations"}}

    assert ActorBox.Workspaces.Store.default_dir(tilde) ==
             Path.join(File.cwd!(), "~/demo/.openhands")
  end

  defp replay(scenario) do
    dir =
      Path.join(System.tmp_dir!(), "actor-box-ws-#{Base.encode16(:crypto.strong_rand_bytes(6))}")

    File.mkdir_p!(dir)
    System.put_env("OH_PERSISTENCE_DIR", dir)

    for name <- Object.get(scenario, "dirs"), do: File.mkdir_p!(Path.join(dir, name))

    for {name, content} <- Object.get(scenario, "files").pairs do
      File.write!(Path.join(dir, name), content)
      File.chmod!(Path.join(dir, name), 0o600)
    end

    config = Object.get(scenario, "config")
    signer = TokenSigner.new_key("qa-kid")

    env =
      if(Object.get(config, "session_key"),
        do: %{"OH_SESSION_API_KEYS_0" => @session_key},
        else: %{}
      )
      |> Map.merge(jwt_env(Object.get(config, "jwt"), signer))

    ActorBox.Config.put(ActorBox.Config.load(env, dir <> "-config.json"))

    for step <- Object.get(scenario, "steps") do
      conn = request(step, signer)
      name = Object.get(step, "name")

      assert conn.status == Object.get(step, "status"), "#{name}: status #{conn.status}"
      assert content_type(conn) == Object.get(step, "content_type"), "#{name}: content type"

      assert answer(conn.resp_body) == Object.get(step, "response"),
             "#{name}: body #{conn.resp_body}"
    end

    entries =
      Path.wildcard(Path.join(dir, "**"), match_dot: true)
      |> Enum.map(fn p -> Path.relative_to(p, dir) <> if(File.dir?(p), do: "/", else: "") end)
      |> Enum.sort()

    assert entries == Object.get(scenario, "entries"), "entries of the persistence directory"

    file = Path.join(dir, "workspaces.json")

    case Object.get(scenario, "after") do
      nil ->
        refute File.regular?(file), "workspaces.json should not exist"

      expected ->
        %File.Stat{mode: mode} = File.stat!(file)

        assert "0o" <> Integer.to_string(Bitwise.band(mode, 0o777), 8) ==
                 Object.get(expected, "mode")

        assert File.read!(file) == Object.get(expected, "text"), "workspaces.json afterwards"
    end
  end

  defp jwt_env(true, signer) do
    %{
      "OH_AUTH_PUBLIC_KEYS_0_KID" => signer.kid,
      "OH_AUTH_PUBLIC_KEYS_0_PUBLIC_KEY" => signer.pem,
      "OH_AUTH_PUBLIC_KEYS_0_ISSUER" => "https://canvas.test",
      "OH_AUTH_PUBLIC_KEYS_0_AUDIENCE" => "agent-server"
    }
  end

  defp jwt_env(_, _signer), do: %{}

  defp request(step, signer) do
    body = Object.get(step, "body")

    headers =
      Object.get(step, "headers", %Object{}).pairs
      |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)

    headers =
      headers ++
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

    headers =
      if body && not List.keymember?(headers, "content-type", 0),
        do: [{"content-type", "application/json"} | headers],
        else: headers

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

  defp answer(text) do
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
