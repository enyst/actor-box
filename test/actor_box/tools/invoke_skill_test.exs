defmodule ActorBox.Tools.InvokeSkillTest do
  use ExUnit.Case, async: true

  alias ActorBox.Tools.InvokeSkill

  # A command that finishes before its OS pid is asked for: the port is
  # closed by then, its output and exit status already in the mailbox.
  test "a command that has already exited still gives its output and status" do
    for {command, code} <- [{"printf hi", 0}, {"printf hi; exit 3", 3}] do
      port =
        Port.open({:spawn_executable, "/bin/sh"}, [
          :binary,
          :exit_status,
          :stream,
          args: ["-c", command]
        ])

      wait_closed(port)
      assert Port.info(port, :os_pid) == nil
      deadline = System.monotonic_time(:millisecond) + 10_000
      assert InvokeSkill.await(port, deadline) == {code, "hi"}
    end
  end

  defp wait_closed(port) do
    if Port.info(port) != nil do
      Process.sleep(10)
      wait_closed(port)
    end
  end
end
