defmodule ActorBox.IntelligentUITest do
  use ExUnit.Case, async: true

  alias ActorBox.IntelligentUI

  # Expected values from openhands-agent-server@99d282b (parse_replies and
  # short_error run on the same inputs).
  test "parse_replies" do
    assert IntelligentUI.parse_replies(
             "1. Yes\n2) No\n- \"Maybe\"\n\u2022 \u2018x\u2019\n\u201cQuoted\u201d"
           ) == ["Yes", "No", "Maybe"]

    assert IntelligentUI.parse_replies("a\r\nb\rc\u2028d") == ["a", "b", "c"]
    assert IntelligentUI.parse_replies("  \n\n  ") == []

    assert IntelligentUI.parse_replies(
             "Same\nSame\nxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\nOk"
           ) == ["Same", "Ok"]

    assert IntelligentUI.parse_replies("007 Bond\n.) dots") == ["Bond", "dots"]
  end

  test "short_error" do
    assert IntelligentUI.short_error(
             "litellm.BadRequestError: OpenAIException - Bad (request_id: r1) thing"
           ) == "Bad thing"

    assert IntelligentUI.short_error("Error: Exception - ") == "Exception"

    assert IntelligentUI.short_error(
             "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
           ) ==
             "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\u2026"

    assert IntelligentUI.short_error("ValueError:  spaced\n  out") == "spaced out"
  end
end
