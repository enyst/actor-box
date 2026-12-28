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

  defp replay(scenario),
    do: ActorBox.ExtensionsReplay.replay(scenario, @session_key, @git_env, "skills/installed")
end
