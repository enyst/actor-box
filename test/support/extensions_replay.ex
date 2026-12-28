defmodule ActorBox.ExtensionsReplay do
  @moduledoc """
  Replays the recordings of the Python server's extension routes
  (`test/fixtures/skills_http.json`, `plugins_http.json`): each scenario
  writes its files under a fresh temporary root (`{root}`), runs its steps,
  and requires the same status and JSON body, normalized as the recorders
  normalize (`{root}`, `<ts>` for `installed_at`, `<sha>` for commit ids,
  an organization clone's folder as `openhands_org_skills_<tmp>`), then the
  same installed folder.
  """

  import ExUnit.Assertions
  import Plug.Test

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  @doc """
  Replays one recorded scenario: its files, symlinks and git repositories
  under a fresh root, each step, then the installed folder `installed`
  (relative to the persistence folder) and, when recorded, the
  `PLUGIN_DATA` folders. `on_root` gets the root before anything is
  written.
  """
  def replay(scenario, session_key, git_env, installed_dir, on_root \\ fn _root -> :ok end) do
    tmp = Path.join(System.tmp_dir!(), "qa-ext-#{Base.encode16(:crypto.strong_rand_bytes(6))}")
    File.mkdir_p!(tmp)
    root = ActorBox.Static.realpath(tmp)
    persist = Path.join(root, "persist")
    System.put_env("HOME", Path.join(root, "home"))
    System.put_env("OH_PERSISTENCE_DIR", persist)
    config_path = Path.join(root, "config.json")
    System.put_env("OPENHANDS_AGENT_SERVER_CONFIG_PATH", config_path)
    File.write!(config_path, JSON.encode!(%{"session_api_keys" => [session_key]}))
    ActorBox.Config.put(ActorBox.Config.load(%{}, config_path))

    on_root.(root)
    write(root, Object.get(scenario, "files"))

    for {link, target} <- Object.get(scenario, "symlinks", %Object{}).pairs do
      File.mkdir_p!(Path.dirname(Path.join(root, link)))
      File.ln_s!(Path.join(root, target), Path.join(root, link))
    end

    for repo <- Object.get(scenario, "repos") do
      File.mkdir_p!(Path.join(root, repo))
      git(Path.join(root, repo), ~w(init -q -b main), git_env)
      commit(Path.join(root, repo), git_env)
    end

    for step <- Object.get(scenario, "steps"), do: run_step(step, root, session_key, git_env)

    assert installed(Path.join(persist, installed_dir), root) ==
             Object.get(scenario, "installed_after")

    if Object.has_key?(scenario, "plugin_data_after") do
      data = Path.join(persist, "plugin-data")

      made =
        case File.ls(data) do
          {:ok, names} ->
            names |> Enum.map(&Regex.replace(~r/-[0-9a-f]{16}$/, &1, "-<hash>")) |> Enum.sort()

          {:error, _} ->
            []
        end

      assert made == Object.get(scenario, "plugin_data_after")
    end

    File.rm_rf!(root)
  end

  defp run_step(step, root, session_key, git_env) do
    name = Object.get(step, "name")

    cond do
      files = Object.get(step, "write") ->
        write(root, files)

      path = Object.get(step, "rm") ->
        File.rm_rf!(Path.join(root, path))

      repo = Object.get(step, "commit") ->
        commit(Path.join(root, repo), git_env)

      branch = Object.get(step, "on_branch") ->
        repo = Path.join(root, Object.get(step, "repo"))

        {_, code} =
          System.cmd("git", ["rev-parse", "--verify", "-q", "refs/heads/" <> branch], cd: repo)

        git(repo, ["checkout", "-q"] ++ if(code == 0, do: [], else: ["-b"]) ++ [branch], git_env)
        write(root, Object.get(step, "files"))
        commit(repo, git_env)
        git(repo, ~w(checkout -q main), git_env)

      true ->
        sub = &String.replace(&1, "{root}", root)
        body = if b = Object.get(step, "body"), do: sub.(b)
        method = Object.get(step, "method") |> String.downcase() |> String.to_atom()

        conn =
          Object.get(step, "headers", %Object{}).pairs
          |> Enum.reduce(conn(method, sub.(Object.get(step, "path")), body), fn {k, v}, c ->
            Plug.Conn.put_req_header(c, String.downcase(k), v)
          end)
          |> Plug.Conn.put_req_header("x-session-api-key", session_key)
          |> ActorBox.Router.call([])

        assert conn.status == Object.get(step, "status"),
               "#{name}: status #{conn.status} #{conn.resp_body}"

        {:ok, data} = PyJSON.decode(conn.resp_body)
        data = if conn.status == 500, do: Object.delete(data, "error_id"), else: data
        actual = normalize(data, root, nil)

        if dump = System.get_env("QA_DUMP") do
          if actual != Object.get(step, "response") do
            File.write!(dump <> ".actual.json", PyJSON.encode_indented!(actual))

            File.write!(
              dump <> ".expected.json",
              PyJSON.encode_indented!(Object.get(step, "response"))
            )
          end
        end

        assert {name, actual} == {name, Object.get(step, "response")}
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

  defp git(repo, args, git_env) do
    {_, 0} = System.cmd("git", args, cd: repo, env: git_env, stderr_to_stdout: true)
  end

  defp commit(repo, git_env) do
    git(repo, ~w(add -A), git_env)
    git(repo, ~w(commit -q -m qa --allow-empty), git_env)
  end
end
