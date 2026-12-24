defmodule ActorBox.FilesHTTPTest.Repeat do
  # The recorder stores a long value that is mostly one short unit repeated
  # as `"<key>_repeat": {"prefix", "unit", "count", "suffix"}`; expand it
  # back.
  alias ActorBox.PyJSON.Object

  def expand(%Object{pairs: pairs}) do
    %Object{pairs: Enum.map(pairs, &expand_pair/1)}
  end

  def expand(list) when is_list(list), do: Enum.map(list, &expand/1)
  def expand(value), do: value

  defp expand_pair({key, %Object{} = value}) do
    with true <- String.ends_with?(key, "_repeat"),
         [prefix, unit, count, suffix] <-
           Enum.map(~w(prefix unit count suffix), &Object.get(value, &1)),
         true <- is_binary(prefix) and is_binary(unit) and is_integer(count) and is_binary(suffix) do
      {String.replace_suffix(key, "_repeat", ""),
       prefix <> String.duplicate(unit, count) <> suffix}
    else
      _ -> {key, expand(value)}
    end
  end

  defp expand_pair({key, value}), do: {key, expand(value)}
end

defmodule ActorBox.FilesHTTPTest do
  # test/fixtures/files_http.json is the Python server's answers to the file
  # routes (scripts/fixtures/gen_files_http.py): each scenario lays down the
  # recorded tree under a fresh temporary root (`{root}`), with `HOME`,
  # `OH_PERSISTENCE_DIR` and the config path pointing into it, runs its steps
  # in order and requires the same status, headers and body for each (JSON
  # with key order, text or bytes, a zip by its entries), then the same tree
  # afterwards. An ETag becomes `<etag>`, a Last-Modified other than the
  # tree's fixed mtime `<now>`, a zip's Content-Length `<length>`, a
  # multipart boundary `<boundary>`.
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import Plug.Test

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Test.TokenSigner

  @fixture_path "test/fixtures/files_http.json"
  @external_resource @fixture_path

  {:ok, fixture} = PyJSON.decode(File.read!(@fixture_path))
  fixture = ActorBox.FilesHTTPTest.Repeat.expand(fixture)
  @session_key Object.get(fixture, "session_key")
  @mtime Object.get(fixture, "mtime")
  @fixed_date "Tue, 14 Nov 2023 22:13:20 GMT"
  @workspace "srv/workspace"
  @skip_after [
    @workspace <> "/conversations",
    @workspace <> "/bash_events",
    @workspace <> "/.openhands",
    "home/.config/browseruse"
  ]
  @trajectory_dir @workspace <> "/conversations/c0ffee01000040008000000000000001"
  @env_names ~w(HOME OH_PERSISTENCE_DIR OPENHANDS_AGENT_SERVER_CONFIG_PATH)

  # The permission scenario needs folders even root cannot write to: the
  # immutable flag. The probe decides at compile time, so a runner that
  # cannot set it skips that scenario instead of passing it.
  probe = Path.join(System.tmp_dir!(), "actor-box-probe-#{System.unique_integer([:positive])}")
  File.mkdir_p!(probe)

  chattr? =
    System.find_executable("chattr") != nil and
      match?({_, 0}, System.cmd("chattr", ["+i", probe], stderr_to_stdout: true)) and
      match?({:error, _}, File.write(Path.join(probe, "x"), ""))

  if chattr?, do: System.cmd("chattr", ["-i", probe])
  File.rm_rf!(probe)
  @chattr chattr?

  setup do
    previous = ActorBox.Config.current()
    env = Map.new(@env_names, &{&1, System.get_env(&1)})

    on_exit(fn ->
      ActorBox.Config.put(previous)
      ActorBox.Conversations.Catalog.reset()
      ActorBox.Conversations.Loaded.reset()

      for {name, value} <- env,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
    end)

    :ok
  end

  for scenario <- Object.get(fixture, "scenarios") do
    @scenario scenario
    if Object.get(scenario, "immutable") != [] and not chattr? do
      @tag skip: "needs chattr +i to refuse writes"
    end

    test "the Python server's answers: #{Object.get(scenario, "name")}" do
      replay(@scenario)
    end
  end

  # The recorder runs again on the Python server and its fresh recording is
  # replayed here, so nothing in the fixture can drift from what Python
  # answers today.
  @tag :python
  @tag timeout: 600_000
  test "live: a fresh Python recording replays the same on actor-box" do
    python = System.get_env("ACTOR_BOX_PYTHON") || flunk("set ACTOR_BOX_PYTHON")

    {out, 0} =
      System.cmd(
        "sh",
        [
          "-c",
          ~s("$0" -I "$1" 2>/dev/null),
          python,
          Path.expand("scripts/fixtures/gen_files_http.py")
        ],
        cd: System.tmp_dir!(),
        env: [{"OPENHANDS_SUPPRESS_BANNER", "1"}]
      )

    {:ok, live} = PyJSON.decode(out)
    live = ActorBox.FilesHTTPTest.Repeat.expand(live)

    for scenario <- Object.get(live, "scenarios"),
        @chattr or Object.get(scenario, "immutable") == [] do
      replay(scenario)
    end
  end

  defp replay(scenario) do
    tmp = Path.join(System.tmp_dir!(), "qa-files-#{Base.encode16(:crypto.strong_rand_bytes(6))}")
    File.mkdir_p!(tmp)
    root = ActorBox.Static.realpath(tmp)
    workspace = Path.join(root, @workspace)

    System.put_env("HOME", String.replace(Object.get(scenario, "home_env"), "{root}", root))
    System.put_env("OH_PERSISTENCE_DIR", Path.join(workspace, ".openhands"))
    System.put_env("OPENHANDS_AGENT_SERVER_CONFIG_PATH", Path.join(workspace, "config.json"))

    lay_down(root, Object.get(scenario, "tree"))

    config = Object.get(scenario, "config")
    signer = TokenSigner.new_key("qa-kid")
    sub = &String.replace(&1, "{root}", root)

    env =
      %{
        "OH_CONVERSATIONS_PATH" => Path.join(workspace, "conversations"),
        "OH_BASH_EVENTS_DIR" => Path.join(workspace, "bash_events"),
        "OH_WORKSPACE_ROOT" =>
          sub.(Object.get(config, "workspace_root", "{root}/" <> @workspace)),
        "OH_CONVERSATION_WORKTREE_ROOT" =>
          sub.(Object.get(config, "conversation_worktree_root", "{root}/#{@workspace}/worktrees"))
      }
      |> Map.merge(
        if Object.get(config, "session_key", true),
          do: %{"OH_SESSION_API_KEYS_0" => @session_key},
          else: %{}
      )
      |> Map.merge(jwt_env(Object.get(config, "jwt"), signer))

    ActorBox.Config.put(ActorBox.Config.load(env, Path.join(workspace, "config.json")))

    immutable = Enum.map(Object.get(scenario, "immutable"), &Path.join(root, &1))
    for path <- immutable, do: {_, 0} = System.cmd("chattr", ["+i", path])

    try do
      for step <- Object.get(scenario, "steps"), do: check_step(step, root, signer)
    after
      for path <- immutable, do: System.cmd("chattr", ["-i", path])
    end

    actual = snapshot(root)
    expected = Object.get(scenario, "after")

    assert actual == expected,
           "the tree afterwards: only actor-box #{inspect(actual -- expected, limit: 5, printable_limit: 300)}; only Python #{inspect(expected -- actual, limit: 5, printable_limit: 300)}"

    File.rm_rf!(root)
  end

  defp check_step(step, root, signer) do
    conn = request(step, root, signer)
    name = Object.get(step, "name")

    if Object.get(step, "setup"),
      do: assert(conn.status == Object.get(step, "status"), "#{name}: #{conn.resp_body}"),
      else: check_answer(step, conn, root, name)
  end

  defp check_answer(step, conn, root, name) do
    expected_headers = Object.get(step, "headers_out")
    actual_headers = headers(conn, root)

    assert conn.status == Object.get(step, "status"), "#{name}: status #{conn.status}"

    expected_headers =
      if List.keymember?(actual_headers, "content-length", 0),
        do: expected_headers,
        else: Enum.reject(expected_headers, fn [k, _] -> k == "content-length" end)

    assert Enum.sort(Enum.map(actual_headers, &Tuple.to_list/1)) == Enum.sort(expected_headers),
           "#{name}: headers"

    body = if Object.get(step, "method") == "HEAD", do: "", else: conn.resp_body

    assert answer(step, body, conn, root) == Object.get(step, "response"),
           "#{name}: body #{inspect(conn.resp_body, limit: 500)}"

    if listing = Object.get(step, "conversations_after") do
      dir = Path.join([root, @workspace, "conversations"])
      assert Enum.sort(File.ls!(dir)) == listing, "#{name}: the conversations folder"
    end
  end

  defp lay_down(root, tree) do
    for entry <- tree do
      path = Path.join(root, Object.get(entry, "path"))

      case Object.get(entry, "kind") do
        "dir" ->
          File.mkdir_p!(path)

        "file" ->
          File.mkdir_p!(Path.dirname(path))
          File.write!(path, content(entry))

        "symlink" ->
          File.ln_s!(Object.get(entry, "target"), path)

        "fifo" ->
          {_, 0} = System.cmd("mkfifo", [path])
      end
    end

    for entry <- tree,
        Object.get(entry, "kind") in ["dir", "file"] and Object.get(entry, "mtime") != "now" do
      File.touch!(Path.join(root, Object.get(entry, "path")), @mtime)
    end
  end

  defp content(entry) do
    case Object.fetch(entry, "b64") do
      {:ok, b64} -> Base.decode64!(b64)
      :error -> Object.get(entry, "text")
    end
  end

  defp snapshot(root) do
    root
    |> walk("")
    |> Enum.sort()
    |> Enum.reject(fn rel ->
      Enum.any?(@skip_after, &(rel == &1 or String.starts_with?(rel, &1 <> "/"))) and
        not String.starts_with?(rel, @trajectory_dir)
    end)
    |> Enum.filter(&git_kept?/1)
    |> Enum.map(fn rel ->
      path = Path.join(root, rel)

      case File.lstat!(path) do
        %File.Stat{type: :symlink} ->
          PyJSON.object(path: rel, kind: "symlink", target: File.read_link!(path))

        %File.Stat{type: :directory} ->
          PyJSON.object(path: rel, kind: "dir")

        %File.Stat{type: :regular} ->
          PyJSON.object([path: rel, kind: "file"] ++ data(File.read!(path)))

        %File.Stat{} ->
          PyJSON.object(path: rel, kind: "fifo")
      end
    end)
  end

  # Creating a conversation runs `git init`, whose files depend on the
  # installed git; keep only the `.git`, `objects` and `refs` folders, as the
  # recorder does.
  defp git_kept?(rel) do
    parts = String.split(rel, "/")

    case Enum.find_index(Enum.drop(parts, -1), &(&1 == ".git")) do
      nil -> true
      i -> Enum.drop(parts, i + 1) in [["objects"], ["refs"]]
    end
  end

  # `Path.rglob("*")`: every entry, not descending into symlinked folders.
  defp walk(root, rel) do
    root
    |> Path.join(rel)
    |> File.ls!()
    |> Enum.flat_map(fn name ->
      child = if rel == "", do: name, else: rel <> "/" <> name

      case File.lstat!(Path.join(root, child)) do
        %File.Stat{type: :directory} -> [child | walk(root, child)]
        _ -> [child]
      end
    end)
  end

  defp data(bytes) do
    if String.valid?(bytes), do: [text: bytes], else: [b64: Base.encode64(bytes)]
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

  defp request(step, root, signer) do
    sub = fn text ->
      text
      |> String.replace("{root}", root)
      |> String.replace("%7Broot%7D", URI.encode(root, &URI.char_unreserved?/1))
    end

    body =
      case Object.fetch(step, "body_b64") do
        {:ok, b64} -> Base.decode64!(b64)
        :error -> if body = Object.get(step, "body"), do: sub.(body)
      end

    headers =
      Object.get(step, "headers", %Object{}).pairs
      |> Enum.map(fn {k, v} -> {String.downcase(k), sub.(v)} end)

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

    method = Object.get(step, "method") |> String.downcase() |> String.to_atom()

    headers
    |> Enum.reduce(conn(method, sub.(Object.get(step, "path")), body), fn
      {"host", v}, c -> %{c | host: v}
      {k, v}, c -> Plug.Conn.put_req_header(c, k, v)
    end)
    |> ActorBox.Router.call([])
  end

  defp headers(conn, root) do
    zip? = String.starts_with?(conn.resp_body || "", "PK")

    Enum.map(conn.resp_headers, fn {k, v} ->
      v =
        case k do
          "etag" -> Regex.replace(~r/"[0-9a-f]{32}"/, v, "<etag>")
          "last-modified" when v != @fixed_date -> "<now>"
          "content-length" when zip? -> "<length>"
          "content-type" -> Regex.replace(~r/boundary=[0-9a-f]{26}/, v, "boundary=<boundary>")
          _ -> v
        end

      {k, String.replace(v, root, "{root}")}
    end)
  end

  defp answer(step, body, conn, root) do
    content_type = conn |> Plug.Conn.get_resp_header("content-type") |> List.first() || ""

    cond do
      String.starts_with?(content_type, "application/json") and body != "" ->
        {:ok, value} = PyJSON.decode(String.replace(body, root, "{root}"))

        value =
          if is_struct(value, Object) and Object.has_key?(value, "error_id"),
            do: Object.put(value, "error_id", "<error_id>"),
            else: value

        PyJSON.object(json: value)

      String.starts_with?(body, "PK\x03\x04") and Object.get(step, "zip_first") ->
        {:ok, [{first, _} | _]} = :zip.unzip(body, [:memory])
        PyJSON.object(zip_first: :unicode.characters_to_binary(first))

      String.starts_with?(body, "PK\x03\x04") ->
        {:ok, entries} = :zip.unzip(body, [:memory])

        PyJSON.object(
          zip:
            Enum.map(entries, fn {name, data} ->
              PyJSON.object([name: :unicode.characters_to_binary(name)] ++ data(data))
            end)
        )

      String.starts_with?(content_type, "multipart/byteranges") ->
        PyJSON.object(data(Regex.replace(~r/[0-9a-f]{26}/, body, "<boundary>")))

      true ->
        PyJSON.object(data(body))
    end
  end
end
