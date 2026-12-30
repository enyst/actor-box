defmodule ActorBox.MCP.SessionsTest do
  use ExUnit.Case, async: true

  alias ActorBox.Agent.Tools.Tool
  alias ActorBox.MCP.Sessions

  defp tool(name), do: %Tool{name: name}

  test "an addition whose tools share a name is refused (add_runtime_tools)" do
    key = "sessions-test-#{System.unique_integer([:positive])}"
    {:ok, _} = Sessions.tools(key, nil)

    assert Sessions.install(key, {[], [tool("a_x"), tool("a_x")]}, ["a"]) ==
             {:error, "Duplicate runtime tool names found: {'a_x'}"}

    assert Sessions.install(key, {[], [tool("a_y")]}, ["a"], ["a_y"]) ==
             {:error, "Duplicate tool names found: {'a_y'}"}

    assert Sessions.install(key, {[], [tool("a_z")]}, ["a"], ["a_y"]) == :ok

    assert Sessions.install(key, {[], [tool("a_z")]}, ["a"]) ==
             {:error, "Duplicate tool names found: {'a_z'}"}

    Sessions.close(key)
  end

  test "only the tools the agent's filter keeps are checked" do
    key = "sessions-test-#{System.unique_integer([:positive])}"
    {:ok, _} = Sessions.tools(key, nil)

    # Server `a` offers `b_echo`, `a_b` offers `echo`, `keep` offers `echo`.
    batch = [tool("a_b_echo"), tool("a_b_echo"), tool("keep_echo")]
    assert Sessions.install(key, {[], batch}, ["a", "a_b", "keep"], [], "^keep") == :ok

    assert Sessions.install(key, {[], [tool("a_b_echo")]}, ["x"], [], "^keep") == :ok

    assert Sessions.install(key, {[], [tool("keep_echo")]}, ["y"], [], "^keep") ==
             {:error, "Duplicate tool names found: {'keep_echo'}"}

    Sessions.close(key)
  end
end
