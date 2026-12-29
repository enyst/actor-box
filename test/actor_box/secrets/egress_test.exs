defmodule ActorBox.Secrets.EgressTest do
  # The gate client's wire beyond what the recorded scenarios' fake gate
  # sends (a Content-Length answer): a chunked answer, an answer without
  # the gate's mark, a connection cut before the answer. Python's httpx
  # reads the first, refuses the second and calls the third unavailable.
  use ExUnit.Case, async: false

  alias ActorBox.PyJSON
  alias ActorBox.Secrets.Egress

  @socket "/tmp/actor-box-egress-test.sock"
  @ref "gate:v1:OPENAI_API_KEY:" <> String.duplicate("A", 43)
  @lease "ohs1_" <> String.duplicate("b", 43)

  setup do
    System.put_env("OH_EGRESS_SOCKET", @socket)

    on_exit(fn ->
      System.delete_env("OH_EGRESS_SOCKET")
      File.rm(@socket)
    end)
  end

  # A gate that answers each connection with the next of `answers` (raw
  # HTTP bytes, or :close to hang up), and reports each request it read.
  defp gate(answers) do
    File.rm(@socket)
    test = self()

    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, ifaddr: {:local, @socket}, active: false, packet: :raw])

    spawn_link(fn ->
      for answer <- answers do
        {:ok, conn} = :gen_tcp.accept(listen)
        send(test, {:request, read_request(conn, "")})
        if answer != :close, do: :gen_tcp.send(conn, answer)
        :gen_tcp.close(conn)
      end
    end)

    :ok
  end

  defp read_request(conn, acc) do
    case String.split(acc, "\r\n\r\n", parts: 2) do
      [head, body] ->
        length =
          case Regex.run(~r/content-length: (\d+)/i, head) do
            [_, n] -> String.to_integer(n)
            nil -> 0
          end

        if byte_size(body) >= length, do: acc, else: more(conn, acc)

      _ ->
        more(conn, acc)
    end
  end

  defp more(conn, acc) do
    {:ok, data} = :gen_tcp.recv(conn, 0, 5_000)
    read_request(conn, acc <> data)
  end

  defp lease_answer,
    do:
      "HTTP/1.1 200 OK\r\nx-openhands-gate: 1\r\ncontent-length: #{byte_size(@lease)}\r\n\r\n" <>
        @lease

  defp body, do: PyJSON.object(model: "gpt-4o-mini", messages: [], max_tokens: 9, user: "x")

  test "a chunked answer is read whole; the request is the gate's" do
    reply = ~s({"id":"r1","choices":[]})
    {a, b} = String.split_at(reply, 7)

    chunked =
      "HTTP/1.1 200 OK\r\nX-OpenHands-Gate: 1\r\ntransfer-encoding: chunked\r\n\r\n" <>
        "#{Integer.to_string(byte_size(a), 16)}\r\n#{a}\r\n" <>
        "#{Integer.to_string(byte_size(b), 16)};ext=1\r\n#{b}\r\n0\r\n\r\n"

    gate([lease_answer(), chunked])
    assert Egress.chat(@ref, body(), 5_000) == {:ok, reply}

    assert_received {:request, mint}
    assert mint =~ "POST /mint HTTP/1.1\r\n"
    assert mint =~ "authorization: Bearer #{@ref}\r\n"

    assert_received {:request, chat}
    assert chat =~ "POST /openai/v1/chat/completions HTTP/1.1\r\n"
    assert chat =~ "authorization: Bearer #{@lease}\r\n"
    # Only the allowed options, max_tokens sent as max_completion_tokens.
    assert String.ends_with?(
             chat,
             ~s(\r\n\r\n{"model":"gpt-4o-mini","messages":[],"max_completion_tokens":9})
           )
  end

  test "an answer without the gate's mark is refused" do
    gate([
      lease_answer(),
      "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\n{}"
    ])

    assert Egress.chat(@ref, body(), 5_000) ==
             {:error,
              {:gate, "Credential gate refused the request. Check scope and registration."}}
  end

  test "a connection cut before the answer: the gate is unavailable" do
    gate([lease_answer(), :close])
    assert Egress.chat(@ref, body(), 5_000) == {:error, {:gate, "Credential gate unavailable."}}
  end

  test "a reference to another slot never reaches the socket" do
    assert Egress.chat("gate:v1:GITHUB_TOKEN:" <> String.duplicate("A", 43), body(), 5_000) ==
             {:error, {:gate, "Invalid gate reference for this credential."}}

    refute_received {:request, _}
  end
end
