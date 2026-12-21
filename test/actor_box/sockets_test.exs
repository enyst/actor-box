defmodule ActorBox.SocketsTest do
  use ExUnit.Case, async: false
  alias ActorBox.Test.{TokenSigner, WsClient}

  @key "qa-socket-key"
  @conversation "/sockets/events/0b3c4d5e6f708192a3b4c5d6e7f80910"

  setup do
    previous = ActorBox.Config.current()
    on_exit(fn -> ActorBox.Config.put(previous) end)
    issuer = TokenSigner.new_key()

    path =
      Path.join(
        System.tmp_dir!(),
        "actor-box-sockets-#{Base.encode16(:crypto.strong_rand_bytes(8))}.json"
      )

    File.write!(path, JSON.encode!(%{"auth_public_keys" => [TokenSigner.config_entry(issuer)]}))
    ActorBox.Config.put(ActorBox.Config.load(%{"OH_SESSION_API_KEYS_0" => @key}, path))

    pid =
      start_supervised!(
        {Bandit, plug: ActorBox.Router, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    %{port: port, issuer: issuer}
  end

  defp open(port, path, headers \\ []) do
    {101, socket} = WsClient.connect(port, path, headers)
    socket
  end

  test "a first-frame key authenticates; a wrong one closes with 4001", %{port: port} do
    socket = open(port, "/sockets/bash-events")
    WsClient.send_text(socket, JSON.encode!(%{type: "auth", session_api_key: @key}))
    assert WsClient.recv(socket, 300) == :timeout

    for frame <- [
          %{type: "auth", session_api_key: "wrong"},
          %{type: "hello", session_api_key: @key},
          %{type: "auth"},
          [1, 2]
        ] do
      socket = open(port, "/sockets/bash-events")
      WsClient.send_text(socket, JSON.encode!(frame))
      assert WsClient.recv(socket) == {:close, 4001, "Authentication failed"}
    end
  end

  test "authentication happens before the conversation is looked up", %{port: port} do
    socket = open(port, @conversation)
    WsClient.send_text(socket, JSON.encode!(%{type: "auth", session_api_key: "wrong"}))
    assert WsClient.recv(socket) == {:close, 4001, "Authentication failed"}

    socket = open(port, @conversation)
    WsClient.send_text(socket, JSON.encode!(%{type: "auth", session_api_key: @key}))
    assert WsClient.recv(socket) == {:close, 4004, "Conversation not found"}
  end

  test "legacy credentials: a good one opens, a bad one refuses the handshake", %{port: port} do
    socket = open(port, "/sockets/bash-events?session_api_key=#{@key}")
    WsClient.send_text(socket, JSON.encode!(%{type: "auth", session_api_key: @key}))
    assert WsClient.recv(socket, 300) == :timeout

    assert {403, _} = WsClient.connect(port, "/sockets/bash-events?session_api_key=wrong")

    assert {403, _} =
             WsClient.connect(port, "/sockets/bash-events", [{"x-session-api-key", "wrong"}])
  end

  test "tokens: api opens; a reader's frames are refused; expiry closes with 4001", %{
    port: port,
    issuer: issuer
  } do
    socket =
      open(port, "/sockets/bash-events", [
        {"authorization", "Bearer " <> TokenSigner.sign(issuer)}
      ])

    assert WsClient.recv(socket, 300) == :timeout

    socket = open(port, "/sockets/bash-events")

    WsClient.send_text(
      socket,
      JSON.encode!(%{type: "auth", token: TokenSigner.sign(issuer, %{"scope" => "api:read"})})
    )

    WsClient.send_text(socket, JSON.encode!(%{command: "ls"}))
    assert {:text, text} = WsClient.recv(socket)

    assert %{"kind" => "BashError", "code" => "Forbidden", "detail" => "This needs write access"} =
             JSON.decode!(text)

    now = System.system_time(:second)
    socket = open(port, "/sockets/bash-events")

    WsClient.send_text(
      socket,
      JSON.encode!(%{
        type: "auth",
        token: TokenSigner.sign(issuer, %{"nbf" => now - 60, "exp" => now + 1})
      })
    )

    assert WsClient.recv(socket, 3000) == {:close, 4001, "Token expired"}
  end
end
