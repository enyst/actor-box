defmodule ActorBox.Skills.PublicTest do
  # test/fixtures/skills_public.json is the public extensions repository as
  # the SDK's load_public_skills loads it from a clone at a fixed path and
  # commit (scripts/fixtures/gen_skills.py): a hash of each skill's dump, a
  # few whole dumps, to_prompt's hash, with and without marketplace
  # filtering. The test needs that clone (the recorder makes it), so it is
  # skipped where the clone is missing or at another commit.
  use ExUnit.Case, async: false
  @moduletag :capture_log

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model
  alias ActorBox.Skills.{Catalog, Loader}

  @fixture_path "test/fixtures/skills_public.json"
  @external_resource @fixture_path
  {:ok, fixture} = PyJSON.decode(File.read!(@fixture_path))
  @fixture fixture
  @path Object.get(fixture, "path")

  head =
    case System.cmd("git", ["rev-parse", "HEAD"],
           cd: (File.dir?(@path) && @path) || "/",
           stderr_to_stdout: true
         ) do
      {out, 0} -> String.trim(out)
      _ -> nil
    end

  if not File.dir?(@path) or head != Object.get(fixture, "commit") do
    @moduletag skip:
                 "needs the extensions clone at #{@path} (#{Object.get(fixture, "commit")}); run gen_skills.py"
  end

  defp dump(skill), do: PyJSON.encode_spaced!(Model.dump(skill, :redact))
  defp digest(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)
  defp hashes(skills), do: Enum.map(skills, &[Model.get(&1, "name"), digest(dump(&1))])

  defp load(marketplace) do
    # The suite turns public skills off (test_helper.exs).
    System.put_env("EXTENSIONS_PATH", @path)
    System.put_env("OH_PUBLIC_SKILLS_ENABLED", "true")

    try do
      Loader.load_public_skills(ref: "main", marketplace_path: marketplace, cache: false)
    after
      System.delete_env("EXTENSIONS_PATH")
      System.put_env("OH_PUBLIC_SKILLS_ENABLED", "false")
    end
  end

  test "every public skill loads as the SDK loads it" do
    skills = load(nil)
    assert hashes(skills) == Object.get(@fixture, "all")

    for {name, expected} <- Object.get(@fixture, "full").pairs do
      assert dump(Enum.find(skills, &(Model.get(&1, "name") == name))) == expected
    end

    assert digest(Catalog.to_prompt(skills)) == Object.get(@fixture, "prompt")
    assert hashes(load("marketplaces/default.json")) == Object.get(@fixture, "default")

    assert Enum.sort(hashes(load("marketplaces/openhands-extensions.json"))) ==
             Object.get(@fixture, "marketplace")
  end
end
