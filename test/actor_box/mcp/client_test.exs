defmodule ActorBox.MCP.ClientTest do
  # A bare command is looked up as Popen looks it up: on the PATH the
  # child gets (the server's env PATH when it sets one).
  use ExUnit.Case, async: true

  alias ActorBox.MCP.Client
  alias ActorBox.PyJSON

  setup do
    dir =
      Path.join(System.tmp_dir!(), "actor-box-mcp-#{Base.encode16(:crypto.strong_rand_bytes(6))}")

    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    server = Path.expand("test/support/mcp/stdio_server.exs")
    elixir = System.find_executable("elixir")
    wrapper = Path.join(bin, "qa-mcp-only-here")
    # The launcher itself needs erl: the wrapper puts this PATH back.
    File.write!(
      wrapper,
      "#!/bin/sh\nPATH=\"#{System.get_env("PATH")}\" exec \"#{elixir}\" \"#{server}\"\n"
    )

    File.chmod!(wrapper, 0o755)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{bin: bin}
  end

  test "a command found only on the server's own PATH starts", %{bin: bin} do
    spec = PyJSON.object(command: "qa-mcp-only-here", env: PyJSON.object(PATH: bin))
    assert {:ok, pid} = Client.start(spec)
    assert {:ok, tools} = Client.connect(pid, 30.0)
    assert "echo" in Enum.map(tools, &PyJSON.Object.get(&1, "name"))
    Client.close(pid)
  end

  test "without that PATH it is not found" do
    spec = PyJSON.object(command: "qa-mcp-only-here")

    result =
      case Client.start(spec) do
        {:ok, pid} -> Client.connect(pid, 30.0)
        error -> error
      end

    assert {:error, "[Errno 2] No such file or directory: 'qa-mcp-only-here'"} = result
  end
end
