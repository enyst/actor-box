defmodule ActorBox.Projects.PromptsTest do
  # The texts against the Python server's own (scripts/fixtures/gen_project_prompt_cases.py).
  use ExUnit.Case, async: true

  alias ActorBox.Projects.Prompts
  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  {:ok, cases} = PyJSON.decode(File.read!("test/fixtures/project_prompt_cases.json"))
  @cases cases

  test "conversation mentions" do
    for c <- Object.get(@cases, "mentions") do
      assert Prompts.mention(Object.get(c, "title"), Object.get(c, "id")) == Object.get(c, "text")
    end
  end

  test "a coordinator's <PROJECT> body" do
    for c <- Object.get(@cases, "contexts") do
      assert Prompts.coordinator_context(
               Object.get(c, "name"),
               Object.get(c, "description"),
               Object.get(c, "id"),
               Object.get(c, "memory")
             ) == Object.get(c, "text")
    end
  end

  test "the project presets' static prompt, with and without a persona" do
    for c <- Object.get(@cases, "static") do
      assert {:ok, {static, _}} = ActorBox.Agent.Prompt.build(Object.get(c, "agent"), [], [])
      assert static == Object.get(c, "text")
    end
  end

  test "the source conversation note" do
    for c <- Object.get(@cases, "notes") do
      assert Prompts.source_conversation_note(Object.get(c, "title"), Object.get(c, "id")) ==
               Object.get(c, "text")
    end
  end
end
