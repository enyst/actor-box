defmodule ActorBox.Test.WsClient do
  @moduledoc "A tiny WebSocket client over :gen_tcp, enough to test auth and close codes."

  def connect(port, path, headers \\ []) do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, packet: :raw])
    key = Base.encode64(:crypto.strong_rand_bytes(16))
    extra = Enum.map_join(headers, "", fn {k, v} -> "#{k}: #{v}\r\n" end)

    :ok =
      :gen_tcp.send(
        socket,
        "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" <>
          "Sec-WebSocket-Key: #{key}\r\nSec-WebSocket-Version: 13\r\n#{extra}\r\n"
      )

    {:ok, response} = recv_headers(socket, "")
    [status_line | _] = String.split(response, "\r\n")
    [_, status | _] = String.split(status_line, " ")
    {String.to_integer(status), socket}
  end

  def send_text(socket, text), do: send_frame(socket, 1, text)

  def send_binary(socket, bytes), do: send_frame(socket, 2, bytes)

  defp send_frame(socket, opcode, text) do
    mask = :crypto.strong_rand_bytes(4)
    len = byte_size(text)

    header =
      if len < 126,
        do: <<1::1, 0::3, opcode::4, 1::1, len::7>>,
        else: <<1::1, 0::3, opcode::4, 1::1, 126::7, len::16>>

    :gen_tcp.send(socket, header <> mask <> mask_payload(text, mask))
  end

  @doc "Next frame: `{:text, data}`, `{:close, code, reason}` or `:timeout`."
  def recv(socket, timeout \\ 2000) do
    with {:ok, <<_fin::1, _::3, opcode::4, 0::1, len::7>>} <- :gen_tcp.recv(socket, 2, timeout),
         {:ok, len} <- ext_len(socket, len),
         {:ok, payload} <- recv_exact(socket, len) do
      case opcode do
        1 -> {:text, payload}
        8 -> parse_close(payload)
        other -> {:opcode, other, payload}
      end
    else
      {:error, :timeout} -> :timeout
      {:error, :closed} -> :closed
    end
  end

  defp parse_close(<<code::16, reason::binary>>), do: {:close, code, reason}
  defp parse_close(_), do: {:close, nil, ""}

  defp ext_len(socket, 126), do: with({:ok, <<n::16>>} <- :gen_tcp.recv(socket, 2), do: {:ok, n})
  defp ext_len(socket, 127), do: with({:ok, <<n::64>>} <- :gen_tcp.recv(socket, 8), do: {:ok, n})
  defp ext_len(_socket, n), do: {:ok, n}

  defp recv_exact(_socket, 0), do: {:ok, ""}
  defp recv_exact(socket, n), do: :gen_tcp.recv(socket, n)

  defp recv_headers(socket, acc) do
    if String.contains?(acc, "\r\n\r\n") do
      {:ok, acc}
    else
      with {:ok, data} <- :gen_tcp.recv(socket, 1, 5000), do: recv_headers(socket, acc <> data)
    end
  end

  defp mask_payload(text, <<m1, m2, m3, m4>>) do
    masks = Stream.cycle([m1, m2, m3, m4])

    text
    |> :binary.bin_to_list()
    |> Enum.zip(masks)
    |> Enum.map(fn {b, m} -> Bitwise.bxor(b, m) end)
    |> :binary.list_to_bin()
  end
end
