defmodule ActorBox.Projects.CommentsTest do
  use ExUnit.Case, async: true

  alias ActorBox.Projects.Comments

  # Each Markdown text and what Python's `plain_text` makes of it.
  @cases "test/fixtures/plain_text_cases.json"
         |> File.read!()
         |> JSON.decode!()
         |> Map.fetch!("cases")

  test "plain_text matches Python's" do
    for %{"markdown" => markdown, "plain" => plain} <- @cases do
      assert Comments.plain_text(markdown) == plain, inspect(markdown)
    end
  end

  test "a quote is found with its whitespace folded" do
    assert Comments.quote_found?("bold\n  text", "a bold text b")
    refute Comments.quote_found?("   ", "anything")
  end
end
