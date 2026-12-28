defmodule ActorBox.BashTest do
  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias ActorBox.{Bash, PyJSON}
  alias ActorBox.PyJSON.Object

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "actor-box-bash-test-#{Base.encode16(:crypto.strong_rand_bytes(6))}"
      )

    on_exit(fn -> File.rm_rf!(dir) end)
    %{service: %{dir: Path.join(dir, "events"), default_cwd: nil, cipher: nil}}
  end

  test "a shutdown kills the command and removes its FIFO, writing no output", %{service: service} do
    {:ok, command, pid} =
      Bash.start(
        service,
        PyJSON.object(command: "sleep 30", cwd: nil, timeout: 60)
      )

    id = Object.get(command, "id")
    tmp = Path.join(System.tmp_dir!(), "actor-box-bash-" <> id)
    wait_until(fn -> File.exists?(Path.join(tmp, "stderr")) end)
    Process.sleep(200)
    ref = Process.monitor(pid)
    Process.exit(pid, :shutdown)
    assert_receive {:DOWN, ^ref, :process, _, :shutdown}, 5000

    refute File.exists?(tmp)
    assert [_command_file] = File.ls!(service.dir)
  end

  test "an empty cwd is the default one", %{service: service} do
    {:ok, command, pid} = Bash.start(service, PyJSON.object(command: "pwd", cwd: "", timeout: 10))
    assert Object.get(command, "cwd") == nil
    Bash.await(pid)

    {[output], nil} =
      ActorBox.Bash.Store.search(service.dir, %{kind: "BashOutput"}, false, nil, 100, nil)

    assert Object.get(output, "exit_code") == 0
    assert Object.get(output, "stdout") == File.cwd!() <> "\n"
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("timed out")
      true -> Process.sleep(20) && wait_until(fun, tries - 1)
    end
  end
end
