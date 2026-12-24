defmodule ActorBox.Skills.YAMLTest do
  # test/fixtures/skills_yaml.json is PyYAML's CSafeLoader (as
  # python-frontmatter calls it) on adversarial YAML and on every
  # frontmatter of the public extensions repository
  # (scripts/fixtures/gen_skills.py): the value's repr(), or an error.
  # ActorBox.Skills.YAML must load the same value (compared through
  # Python's repr) or fail too.
  use ExUnit.Case, async: true

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Skills.{Frontmatter, YAML}

  @fixture_path "test/fixtures/skills_yaml.json"
  @external_resource @fixture_path
  {:ok, fixture} = PyJSON.decode(File.read!(@fixture_path))
  @cases Object.get(fixture, "cases")

  # PyYAML loads these; the Elixir loader refuses them (see its moduledoc).
  @unsupported ["a: !!binary aGk=", "? a\n: b"]

  test "YAML loads as PyYAML does" do
    failures =
      for c <- @cases,
          text = Object.get(c, "yaml"),
          text not in @unsupported,
          got = YAML.load(text),
          not same?(Object.get(c, "repr"), got) do
        "#{Object.get(c, "name")}: #{inspect(text)}\n  python: #{Object.get(c, "repr") || Object.get(c, "error")}\n  elixir: #{inspect(got)}"
      end

    assert failures == [], Enum.join(failures, "\n")
    assert length(@cases) > 400
  end

  test "the YAML PyYAML loads but this loader refuses fails cleanly" do
    for text <- @unsupported, do: assert({:error, _} = YAML.load(text))
  end

  defp same?(nil, {:error, _}), do: true
  defp same?(repr, {:ok, value}) when is_binary(repr), do: YAML.py_repr(value) == repr
  defp same?(_, _), do: false

  test "Python's str() and repr() of loaded values" do
    {:ok, value} =
      YAML.load("a: 2001-12-14 21:59:43.10 -5\nb: 2024-01-05\nc: [1.0, .inf, ~, yes]")

    assert YAML.py_str(Object.get(value, "a")) == "2001-12-14 21:59:43.100000-05:00"
    assert YAML.py_str(Object.get(value, "b")) == "2024-01-05"
    assert YAML.py_str(Object.get(value, "c")) == "[1.0, inf, None, True]"
  end

  test "frontmatter splits as python-frontmatter does" do
    assert {:ok, %Object{pairs: [{"a", 1}]}, "body"} = Frontmatter.load("---\na: 1\n---\nbody\n")
    assert {:ok, %Object{pairs: []}, "---\na: 1"} = Frontmatter.load("  ---\na: 1\n")
    assert {:ok, %Object{pairs: [{"a", 1}]}, "x"} = Frontmatter.load("{\n\"a\": 1\n}\nx")
    assert {:error, _} = Frontmatter.load("---\n1: x\n---\n")
    assert {:error, _} = Frontmatter.load("---\ncontent: x\n---\n")
    assert {:ok, %Object{pairs: []}, "b"} = Frontmatter.load("---\n- x\n---\nb")
  end
end
