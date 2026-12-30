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

  describe "one helper call per agent message" do
    test "overlapping requests share the asking one's answer" do
      key = {"conv", "event-#{System.unique_integer()}"}
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      compute = fn ->
        Agent.update(calls, &(&1 + 1))
        Process.sleep(200)
        ["Yes"]
      end

      tasks = for _ <- 1..3, do: Task.async(fn -> IntelligentUI.shared_replies(key, compute) end)
      assert Enum.map(tasks, &Task.await/1) == [["Yes"], ["Yes"], ["Yes"]]
      assert Agent.get(calls, & &1) == 1

      # Cached afterwards.
      assert IntelligentUI.shared_replies(key, fn -> flunk("asked again") end) == ["Yes"]
    end

    test "nothing from the helper is not cached" do
      key = {"conv", "event-#{System.unique_integer()}"}
      assert IntelligentUI.shared_replies(key, fn -> nil end) == nil
      assert IntelligentUI.shared_replies(key, fn -> ["Later"] end) == ["Later"]
    end

    test "a waiter asks in place of an asker that died" do
      key = {"conv", "event-#{System.unique_integer()}"}
      parent = self()

      asker =
        spawn(fn ->
          IntelligentUI.shared_replies(key, fn ->
            send(parent, :asking)
            Process.sleep(:infinity)
          end)
        end)

      assert_receive :asking
      waiter = Task.async(fn -> IntelligentUI.shared_replies(key, fn -> ["Mine"] end) end)
      Process.sleep(50)
      Process.exit(asker, :kill)
      assert Task.await(waiter) == ["Mine"]
    end
  end
end
