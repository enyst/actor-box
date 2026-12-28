defmodule ActorBox.Skills.LoaderTest do
  # test/fixtures/skills_load.json is the SDK's skill loading on skill trees
  # under /tmp/actor-box-qa-skills (scripts/fixtures/gen_skills.py): the
  # trees are written again here, the same loaders run through
  # ActorBox.Skills, and every skill must dump (model_dump(mode="json"),
  # as json.dumps writes it) to the same bytes, in the same order. Then the
  # git cache against a local bare repository with fixed commit dates,
  # to_prompt, match_trigger and path globs.
  use ExUnit.Case, async: false
  @moduletag :capture_log

  alias ActorBox.{FileLock, PyJSON}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model
  alias ActorBox.Skills.{Catalog, GitCache, Loader, Skill}

  @fixture_path "test/fixtures/skills_load.json"
  @external_resource @fixture_path
  {:ok, fixture} = PyJSON.decode(File.read!(@fixture_path))
  @fixture fixture
  @root Object.get(fixture, "root")
  @lock "/tmp/actor-box-qa-skills.lock"

  @git_env [
    {"GIT_AUTHOR_NAME", "QA"},
    {"GIT_AUTHOR_EMAIL", "qa@example.com"},
    {"GIT_COMMITTER_NAME", "QA"},
    {"GIT_COMMITTER_EMAIL", "qa@example.com"},
    {"GIT_AUTHOR_DATE", "2026-01-01T00:00:00+00:00"},
    {"GIT_COMMITTER_DATE", "2026-01-01T00:00:00+00:00"},
    {"GIT_CONFIG_NOSYSTEM", "1"},
    {"HOME", "/tmp/actor-box-qa-skills"}
  ]

  defp with_root(fun) do
    File.touch!(@lock)
    FileLock.with_lock(@lock, fn -> fresh_root(fun) end, wait: :infinity)
  end

  defp fresh_root(fun) do
    File.rm_rf!(@root)
    File.mkdir_p!(@root)
    fun.()
  end

  for c <- Object.get(fixture, "cases") do
    @case c
    test "skill loading: #{Object.get(c, "name")}" do
      with_root(fn -> replay(@case) end)
    end
  end

  defp replay(c) do
    root = Path.join([@root, "cases", Object.get(c, "name")])
    materialize(root, Object.get(c, "files"))

    for dir <- Object.get(c, "git_init", []),
        do:
          {_, 0} =
            System.cmd("git", ["init", "-q", "-b", "main"],
              cd: Path.join(root, dir),
              env: @git_env
            )

    for op <- Object.get(c, "ops") do
      spec = Object.get(op, "op")
      expected = Object.get(op, "result")
      got = with_env(root, Object.get(spec, "env", %Object{}), fn -> run(root, spec) end)
      expected = normalize(expected)

      assert got == expected,
             "#{Object.get(c, "name")} #{PyJSON.encode!(spec)}\n#{first_difference(got, expected)}"
    end
  end

  defp materialize(root, %Object{pairs: files}) do
    for {rel, spec} <- files do
      path = Path.join(root, rel)
      File.mkdir_p!(Path.dirname(path))

      case spec do
        text when is_binary(text) -> File.write!(path, text)
        %Object{pairs: [{"base64", b64}]} -> File.write!(path, Base.decode64!(b64))
        %Object{pairs: [{"symlink", target}]} -> File.ln_s!(target, path)
        %Object{pairs: [{"dir", true}]} -> File.mkdir_p!(path)
      end
    end
  end

  defp with_env(root, %Object{pairs: pairs}, fun) do
    saved = for {k, _} <- pairs, do: {k, System.get_env(k)}
    put_env(Enum.map(pairs, fn {k, v} -> {k, v && String.replace(v, "{root}", root)} end))

    try do
      fun.()
    after
      put_env(saved)
    end
  end

  defp put_env(pairs) do
    for {k, v} <- pairs, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
  end

  defp dump(skill), do: PyJSON.encode_spaced!(Model.dump(skill, :redact))
  defp dumps(skills), do: Enum.map(skills, &dump/1)

  defp home_opts(root, spec) do
    case Object.get(spec, "home") do
      nil ->
        [cache: false]

      home ->
        [
          home: Path.join(root, home),
          persistence_dir: Path.join([root, home, ".openhands"]),
          cache: false
        ]
    end
  end

  defp run(root, spec) do
    path = fn key -> Object.get(spec, key) && Path.join(root, Object.get(spec, key)) end
    opts = home_opts(root, spec)

    case Object.get(spec, "kind") do
      "file" ->
        case Skill.load(path.("path"),
               skill_base_dir: path.("base"),
               strict: Object.get(spec, "strict", true)
             ) do
          {:ok, skill} -> PyJSON.object(dump: dump(skill))
          {:error, _} -> :error
        end

      "dir" ->
        {repo, knowledge, agent} = Loader.load_skills_from_dir(path.("path"))
        named = fn d -> Enum.map(d, fn {n, s} -> [n, dump(s)] end) end
        PyJSON.object(repo: named.(repo), knowledge: named.(knowledge), agent: named.(agent))

      "user" ->
        dumps(Loader.load_user_skills(opts))

      "project" ->
        dumps(Loader.load_project_skills(path.("path")))

      "public" ->
        marketplace = Object.get(spec, "marketplace", "marketplaces/default.json")

        got =
          dumps(
            Loader.load_public_skills(ref: "main", marketplace_path: marketplace, cache: false)
          )

        if Object.get(spec, "sorted"), do: Enum.sort(got), else: got

      "available" ->
        Loader.load_available_skills(
          path.("work"),
          opts ++
            [
              include_user: Object.get(spec, "user", false),
              include_project: Object.get(spec, "project", false),
              include_public: Object.get(spec, "public", false)
            ]
        )
        |> Enum.map(fn {n, s} -> [n, dump(s)] end)

      "profile" ->
        dumps(Loader.discover_profile_skills(opts))

      "public_names" ->
        opts |> Loader.discover_public_skill_names() |> Enum.sort()

      "all" ->
        {:ok, %{skills: skills, sources: sources}} =
          Loader.load_all_skills(opts ++ [load_org: false, project_dir: path.("work")])

        PyJSON.object(skills: dumps(skills), sources: sources)
    end
  end

  defp first_difference(%Object{pairs: got}, %Object{pairs: expected}),
    do: first_difference(got, expected)

  defp first_difference(got, expected) when is_list(got) and is_list(expected) do
    pairs =
      Enum.zip(
        got ++ List.duplicate(nil, max(0, length(expected) - length(got))),
        expected ++ List.duplicate(nil, max(0, length(got) - length(expected)))
      )

    case Enum.find(pairs, fn {g, e} -> g != e end) do
      {{k, g}, {k, e}} when is_list(g) and is_list(e) ->
        "#{k}: " <> first_difference(g, e)

      {g, e} when is_list(g) and is_list(e) ->
        first_difference(g, e)

      {g, e} ->
        "elixir: #{inspect(g, limit: :infinity, printable_limit: 2000)}\npython: #{inspect(e, limit: :infinity, printable_limit: 2000)}"

      nil ->
        ""
    end
  end

  defp first_difference(got, expected),
    do: "elixir: #{inspect(got)}\npython: #{inspect(expected)}"

  # Python records a failed Skill.load as {"error": <exception type>}.
  defp normalize(%Object{pairs: [{"error", _}]}), do: :error
  defp normalize(other), do: other

  test "the git cache clones, updates, pins and falls back as the SDK does" do
    with_root(fn ->
      git = Object.get(@fixture, "git")
      base = Path.join(@root, "git")
      origin = Path.join(base, "origin.git")
      work = Path.join(base, "work")
      cache = Path.join(base, "cache")

      sh = fn args, cwd, env ->
        {_, 0} =
          System.cmd("git", args, cd: cwd || @root, env: @git_env ++ env, stderr_to_stdout: true)
      end

      File.mkdir_p!(base)
      sh.(["init", "-q", "--bare", "-b", "main", origin], nil, [])
      sh.(["clone", "-q", origin, work], nil, [])
      File.mkdir_p!(Path.join(work, "skills"))
      File.write!(Path.join([work, "skills", "one.md"]), "first skill\n")
      sh.(["add", "."], work, [])
      sh.(["commit", "-q", "-m", "one"], work, [])
      sh.(["tag", "v1"], work, [])
      sh.(["push", "-q", "origin", "main", "v1"], work, [])
      assert git_out(["rev-parse", "HEAD"], work) == Object.get(git, "first")

      url = "file://#{origin}"
      [s1, s2, s3, s4, s5, s6, s7, s8] = Object.get(git, "steps")

      step = fn expected ->
        assert_step(
          expected,
          GitCache.clone_or_update(
            url,
            Path.join(cache, "public-skills"),
            Object.get(expected, "ref")
          ),
          cache
        )
      end

      step.(s1)
      File.write!(Path.join([work, "skills", "two.md"]), "second skill\n")
      sh.(["add", "."], work, [])

      later = [
        {"GIT_COMMITTER_DATE", "2026-01-02T00:00:00+00:00"},
        {"GIT_AUTHOR_DATE", "2026-01-02T00:00:00+00:00"}
      ]

      sh.(["commit", "-q", "-m", "two"], work, later)
      sh.(["push", "-q", "origin", "main"], work, [])
      Enum.each([s2, s3, s4, s5, s6], step)

      persist = Path.join(base, "persist")

      public =
        Loader.load_public_skills(
          repo_url: url,
          ref: "v1",
          marketplace_path: nil,
          persistence_dir: persist,
          cache: false
        )

      assert dumps(public) == Object.get(git, "public")

      assert persist
             |> Path.join("cache/skills/*")
             |> Path.wildcard(match_dot: true)
             |> Enum.map(&Path.relative_to(&1, persist))
             |> Enum.sort() ==
               Object.get(git, "public_cache")

      File.rename!(origin, Path.join(base, "moved.git"))
      step.(s7)
      step.(s8)
    end)
  end

  defp assert_step(expected, result, cache) do
    repo = Path.join(cache, "public-skills")
    ref = Object.get(expected, "ref")

    got =
      PyJSON.object(
        ref: ref,
        result: result,
        head: git_out(["rev-parse", "HEAD"], repo),
        branch: git_out(["config", "--get", "openhands.requested-branch"], repo),
        refs: git_out(["for-each-ref", "--format=%(refname) %(objectname)"], repo),
        pinned: GitCache.pinned?(repo, ref)
      )

    assert got == expected, "git step #{ref}"
  end

  defp git_out(args, cwd) do
    {out, _} = System.cmd("git", args, cd: cwd, env: @git_env, stderr_to_stdout: false)
    String.trim(out)
  end

  defp build(%Object{pairs: pairs}) do
    {:ok, skill} = Skill.build(pairs)
    skill
  end

  test "to_prompt writes <available_skills> as the SDK does" do
    prompts = Object.get(@fixture, "prompts")
    skills = Enum.map(Object.get(prompts, "skills"), &build/1)
    assert dumps(skills) == Object.get(prompts, "dumps")
    assert Catalog.to_prompt(skills) == Object.get(prompts, "prompt")
    assert Catalog.to_prompt(skills, 20) == Object.get(prompts, "prompt_20")
    assert Catalog.to_prompt([]) == Object.get(prompts, "empty")
  end

  test "match_trigger, match_path_trigger, get_skill_type and path globs" do
    t = Object.get(@fixture, "triggers")
    skills = Enum.map(Object.get(t, "skills"), &build/1)
    assert dumps(skills) == Object.get(t, "dumps")
    assert Enum.map(skills, &Skill.skill_type/1) == Object.get(t, "types")
    messages = Object.get(t, "messages")
    paths = Object.get(t, "paths")

    assert Enum.map(skills, fn s -> Enum.map(messages, &Skill.match_trigger(s, &1)) end) ==
             Object.get(t, "matches")

    assert Enum.map(skills, fn s -> Enum.map(paths, &Skill.match_path_trigger(s, &1)) end) ==
             Object.get(t, "path_matches")

    for [p, g, expected] <- Object.get(t, "globs"),
        do: assert(Skill.path_matches_glob?(p, g) == expected, "#{p} ~ #{g}")
  end

  test "merging skill lists" do
    {:ok, a} = Skill.build(name: "a", content: "1")
    {:ok, b} = Skill.build(name: "b", content: "2")
    {:ok, a2} = Skill.build(name: "a", content: "3")
    assert Catalog.merge_skills_by_name([a, b], [a2]) == [a, b]
    assert Catalog.merge_skills_by_name([b], [a, a2]) == [b, a]
    assert Loader.merge_skills([[a, b], [a2]]) == [a2, b]
  end

  test "the sandbox skill lists the WORKER_ URLs, registered marketplaces are not ported" do
    {:ok, %{skills: [skill], sources: sources}} =
      Loader.load_all_skills(
        load_public: false,
        load_user: false,
        load_project: false,
        sandbox_exposed_urls: [
          %{name: "WORKER_1", url: "http://x", port: 1},
          %{name: "VSCODE", url: "http://v", port: 2},
          %{name: "WORKER_2", url: "http://y", port: 3}
        ]
      )

    assert Model.get(skill, "name") == "work_hosts"
    assert Model.get(skill, "trigger") == nil

    assert Model.get(skill, "content") ==
             "The user has access to the following hosts for accessing a web application, " <>
               "each of which has a corresponding port:\n* http://x (port 1)\n* http://y (port 3)"

    assert Object.get(sources, "sandbox") == 1

    assert {:error, "Not implemented in actor-box yet: " <> _} =
             Loader.load_all_skills(auto_load_marketplaces: 1)

    assert {:ok, _} =
             Loader.load_all_skills(
               auto_load_marketplaces: 1,
               load_public: false,
               load_user: false,
               load_project: false
             )
  end
end
