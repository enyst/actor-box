defmodule ActorBox.CatalogsHTTPTest do
  # test/fixtures/catalogs_http.json is the Python server's two public
  # marketplace catalogs (scripts/fixtures/gen_catalogs_http.py), read from
  # a local git repository standing in for the public extensions
  # repository: `:public_skills_repo` points at it, as the recorder patches
  # PUBLIC_SKILLS_REPO. Replayed with ActorBox.ExtensionsReplay, the
  # catalogs' caches cleared before each scenario.
  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  @fixture_path "test/fixtures/catalogs_http.json"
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
      Application.delete_env(:actor_box, :public_skills_repo)
      ActorBox.Marketplace.Catalogs.clear()

      for {name, value} <- env,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
    end)

    System.put_env("OH_PUBLIC_CATALOG_ENABLED", "true")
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
          Path.expand("scripts/fixtures/gen_catalogs_http.py")
        ],
        cd: System.tmp_dir!(),
        env: [{"OPENHANDS_SUPPRESS_BANNER", "1"}]
      )

    {:ok, live} = PyJSON.decode(out)
    for scenario <- Object.get(live, "scenarios"), do: replay(scenario)
  end

  defp replay(scenario) do
    ActorBox.ExtensionsReplay.replay(
      scenario,
      @session_key,
      @git_env,
      "plugins/installed",
      fn root ->
        ActorBox.Marketplace.Catalogs.clear()
        Application.put_env(:actor_box, :public_skills_repo, "file://#{root}/extensions")
      end
    )
  end
end
