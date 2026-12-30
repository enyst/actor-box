defmodule ActorBox.LLM.HTTPOwnerTest do
  # An LLM call whose caller dies is cancelled, its connection closed, and
  # the LLM profile ends with the application.
  use ExUnit.Case, async: false

  alias ActorBox.LLM.{HTTP, HTTPProfile}

  defp listen do
    {:ok, sock} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(sock)
    {sock, port}
  end

  # A server that takes the request, never answers, and reports when the
  # client closes the connection.
  defp held_server(sock, test) do
    spawn_link(fn ->
      {:ok, conn} = :gen_tcp.accept(sock)
      {:ok, _request} = :gen_tcp.recv(conn, 0)
      send(test, :asked)

      case :gen_tcp.recv(conn, 0, 10_000) do
        {:error, :closed} -> send(test, :closed)
        other -> send(test, {:still_open, other})
      end
    end)
  end

  defp req(port),
    do: %{url: "http://127.0.0.1:#{port}/v1/chat", headers: [], body: "{}", stream: false}

  test "a caller that dies with its call out has the connection closed" do
    {sock, port} = listen()
    held_server(sock, self())
    caller = spawn(fn -> HTTP.request(req(port), 60_000) end)
    assert_receive :asked, 5_000
    Process.exit(caller, :kill)
    assert_receive :closed, 5_000
  end

  test "stopping the profile's owner closes its calls and answers their callers" do
    {sock, port} = listen()
    held_server(sock, self())
    test = self()
    caller = spawn(fn -> send(test, {:answer, HTTP.request(req(port), 60_000)}) end)
    assert_receive :asked, 5_000
    [{_ref, ^caller, owner}] = :ets.tab2list(HTTPProfile)
    :ok = Supervisor.terminate_child(ActorBox.Supervisor, HTTPProfile)
    assert_receive :closed, 5_000
    # The caller is answered at once, and the call's owner retires.
    assert_receive {:answer, {:error, :shutdown}}, 1_000
    Process.sleep(50)
    refute Process.alive?(owner)
    refute HTTPProfile.profile() in Enum.map(:inets.services(), &elem(&1, 1))
    {:ok, _} = Supervisor.restart_child(ActorBox.Supervisor, HTTPProfile)
  end
end
