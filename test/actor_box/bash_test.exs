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

  test "quick commands always finish with their output and leave nothing behind", %{
    service: service
  } do
    for _ <- 1..100 do
      {:ok, command, pid} =
        Bash.start(service, PyJSON.object(command: "pwd", cwd: nil, timeout: 10))

      Bash.await(pid)
      id = Object.get(command, "id")
      refute File.exists?(Path.join(System.tmp_dir!(), "actor-box-bash-" <> id))

      {[output], nil} =
        ActorBox.Bash.Store.search(
          service.dir,
          %{kind: "BashOutput", command_id: id},
          false,
          nil,
          10,
          nil
        )

      assert Object.get(output, "exit_code") == 0
    end
  end

  # At shutdown children stop in reverse order: the running-commands table
  # must outlive the runners, which unregister as they end.
  test "the running-commands table starts before the runners" do
    ids = ActorBox.Supervisor |> Supervisor.which_children() |> Enum.map(&elem(&1, 0))
    running = Enum.find_index(ids, &(&1 == ActorBox.Bash.Running))
    runners = Enum.find_index(ids, &(&1 == ActorBox.Bash.Runners))
    # which_children lists the last started first.
    assert runners < running
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("timed out")
      true -> Process.sleep(20) && wait_until(fun, tries - 1)
    end
  end
end
