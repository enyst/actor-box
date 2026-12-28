defmodule ActorBox.SkillsHTTPTest do
  # test/fixtures/skills_http.json is the Python server's answers to the
  # /api/skills routes (scripts/fixtures/gen_skills_http.py). Each scenario
  # writes its files and git repositories under a fresh temporary root
  # (`{root}`), runs its steps, and requires the same status and JSON body,
  # normalized as the recorder normalizes (`{root}`, `<ts>` for
  # `installed_at`, `<sha>` for commit ids, an organization clone's folder
  # as `openhands_org_skills_<tmp>`), then the same installed skills folder.
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import Plug.Test

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  @fixture_path "test/fixtures/skills_http.json"
  @external_resource @fixture_path

  {:ok, fixture} = PyJSON.decode(File.read!(@fixture_path))
  @session_key Object.get(fixture, "session_key")
  @git_env Object.get(fixture, "git_env").pairs
  @env_names ~w(HOME OH_PERSISTENCE_DIR OPENHANDS_AGENT_SERVER_CONFIG_PATH OH_PUBLIC_CATALOG_ENABLED)

  setup do
    previous = ActorBox.Config.current()
    env = Map.new(@env_names, &{&1, System.get_env(&1)})

    on_exit(fn ->
      ActorBox.Config.put(previous)

      for {name, value} <- env,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
    end)

    System.put_env("OH_PUBLIC_CATALOG_ENABLED", "false")
    :ok
  end

  for scenario <- Object.get(fixture, "scenarios") do
    @scenario scenario
    test "the Python server's answers: #{Object.get(scenario, "name")}" do
      replay(@scenario)
    end
  end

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
          Path.expand("scripts/fixtures/gen_skills_http.py")
        ],
        cd: System.tmp_dir!(),
        env: [{"OPENHANDS_SUPPRESS_BANNER", "1"}]
      )

    {:ok, live} = PyJSON.decode(out)
    for scenario <- Object.get(live, "scenarios"), do: replay(scenario)
  end

  defp replay(scenario) do
    tmp = Path.join(System.tmp_dir!(), "qa-skills-#{Base.encode16(:crypto.strong_rand_bytes(6))}")
    File.mkdir_p!(tmp)
    root = ActorBox.Static.realpath(tmp)
    persist = Path.join(root, "persist")
    System.put_env("HOME", Path.join(root, "home"))
    System.put_env("OH_PERSISTENCE_DIR", persist)
    config_path = Path.join(root, "config.json")
    System.put_env("OPENHANDS_AGENT_SERVER_CONFIG_PATH", config_path)
    File.write!(config_path, JSON.encode!(%{"session_api_keys" => [@session_key]}))
    ActorBox.Config.put(ActorBox.Config.load(%{}, config_path))

    write(root, Object.get(scenario, "files"))

    for repo <- Object.get(scenario, "repos") do
      File.mkdir_p!(Path.join(root, repo))
      git(Path.join(root, repo), ~w(init -q -b main))
      commit(Path.join(root, repo))
    end

    for step <- Object.get(scenario, "steps"), do: run_step(step, root)

    assert installed(Path.join(persist, "skills/installed"), root) ==
             Object.get(scenario, "installed_after")

    File.rm_rf!(root)
  end

  defp run_step(step, root) do
    name = Object.get(step, "name")

    cond do
      files = Object.get(step, "write") ->
        write(root, files)

      path = Object.get(step, "rm") ->
        File.rm_rf!(Path.join(root, path))

      repo = Object.get(step, "commit") ->
        commit(Path.join(root, repo))

      branch = Object.get(step, "on_branch") ->
        repo = Path.join(root, Object.get(step, "repo"))

        {_, code} =
          System.cmd("git", ["rev-parse", "--verify", "-q", "refs/heads/" <> branch], cd: repo)

        git(repo, ["checkout", "-q"] ++ if(code == 0, do: [], else: ["-b"]) ++ [branch])
        write(root, Object.get(step, "files"))
        commit(repo)
        git(repo, ~w(checkout -q main))

      true ->
        sub = &String.replace(&1, "{root}", root)
        body = if b = Object.get(step, "body"), do: sub.(b)
        method = Object.get(step, "method") |> String.downcase() |> String.to_atom()

        conn =
          Object.get(step, "headers", %Object{}).pairs
          |> Enum.reduce(conn(method, sub.(Object.get(step, "path")), body), fn {k, v}, c ->
            Plug.Conn.put_req_header(c, String.downcase(k), v)
          end)
          |> Plug.Conn.put_req_header("x-session-api-key", @session_key)
          |> ActorBox.Router.call([])

        assert conn.status == Object.get(step, "status"),
               "#{name}: status #{conn.status} #{conn.resp_body}"

        {:ok, data} = PyJSON.decode(conn.resp_body)
        data = if conn.status == 500, do: Object.delete(data, "error_id"), else: data
        assert {name, normalize(data, root, nil)} == {name, Object.get(step, "response")}
    end
  end

  defp installed(base, root) do
    if File.exists?(base) do
      files =
        Path.wildcard(Path.join(base, "**"), match_dot: true)
        |> Enum.filter(&File.regular?/1)
        |> Enum.map(&Path.relative_to(&1, base))
        |> Enum.reject(&(".git" in Path.split(&1)))
        |> Enum.sort()
        |> Enum.map(fn rel ->
          text = File.read!(Path.join(base, rel))

          text =
            if Path.basename(rel) == ".installed.json" do
              {:ok, data} = PyJSON.decode(text)
              data |> normalize(root, nil) |> PyJSON.encode_indented!()
            else
              normalize(text, root, nil)
            end

          PyJSON.object(path: rel, text: text)
        end)

      gits =
        Path.wildcard(Path.join(base, "*/.git"), match_dot: true)
        |> Enum.sort()
        |> Enum.map(&PyJSON.object(path: Path.relative_to(&1, base), text: nil))

      files ++ gits
    else
      []
    end
  end

  defp normalize(%Object{pairs: pairs}, root, _key),
    do: %Object{pairs: Enum.map(pairs, fn {k, v} -> {k, normalize(v, root, k)} end)}

  defp normalize(list, root, _key) when is_list(list),
    do: Enum.map(list, &normalize(&1, root, nil))

  defp normalize(_value, _root, "installed_at"), do: "<ts>"

  defp normalize(text, root, _key) when is_binary(text) do
    text = String.replace(text, root, "{root}")
    text = Regex.replace(~r{/openhands_org_skills_[^/]*/}, text, "/openhands_org_skills_<tmp>/")
    Regex.replace(~r/(?<![0-9a-f])[0-9a-f]{40}(?![0-9a-f])/, text, "<sha>")
  end

  defp normalize(value, _root, _key), do: value

  defp write(root, %Object{pairs: files}) do
    for {name, text} <- files do
      path = Path.join(root, name)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, String.replace(text, "{root}", root))
    end
  end

  defp git(repo, args) do
    {_, 0} = System.cmd("git", args, cd: repo, env: @git_env, stderr_to_stdout: true)
  end

  defp commit(repo) do
    git(repo, ~w(add -A))
    git(repo, ~w(commit -q -m qa --allow-empty))
  end
end
