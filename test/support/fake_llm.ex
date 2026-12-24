defmodule ActorBox.Test.FakeLLM do
  @moduledoc """
  The scripted OpenAI-compatible server of
  `scripts/fixtures/gen_agent_run_http.py`, in Elixir: each
  `POST /v1/chat/completions` is recorded (method, path, the headers in
  `@headers`, the body text) and answered with the next reply of the
  script: `{"json": body}` or `{"sse": [chunk]}` (server-sent events ending
  with `data: [DONE]`), with an optional `status`; a reply with
  `"gate": true` is held until `release/1`. An exhausted script answers 500.
  """

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  @headers ~w(content-type accept authorization http-referer x-title x-litellm-session-id)

  @doc "Start a server with `script` (a list of reply objects): `%{url:, agent:, pid:}`."
  def start(script) do
    {:ok, agent} = Agent.start(fn -> %{script: script, requests: [], open: false} end)

    {:ok, pid} =
      Bandit.start_link(
        plug: {__MODULE__.Plug, agent},
        ip: {127, 0, 0, 1},
        port: 0,
        startup_log: false
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    %{url: "http://127.0.0.1:#{port}", agent: agent, pid: pid}
  end

  @doc "Stop the server."
  def stop(%{agent: agent, pid: pid}) do
    Supervisor.stop(pid)
    Agent.stop(agent)
  end

  @doc "Let held replies go."
  def release(%{agent: agent}), do: Agent.update(agent, &%{&1 | open: true})

  @doc "The requests so far, in order: `%{method:, path:, headers: [{k, v}], body:}`."
  def requests(%{agent: agent}), do: Agent.get(agent, &Enum.reverse(&1.requests))

  @doc false
  def headers, do: @headers

  defmodule Plug do
    @moduledoc false
    @behaviour Elixir.Plug

    alias ActorBox.Test.FakeLLM

    @impl true
    def init(agent), do: agent

    @impl true
    def call(conn, agent) do
      {:ok, body, conn} = Elixir.Plug.Conn.read_body(conn, length: 100_000_000)

      headers =
        for name <- FakeLLM.headers(),
            value <- Elixir.Plug.Conn.get_req_header(conn, name),
            do: {name, value}

      request = %{method: conn.method, path: conn.request_path, headers: headers, body: body}

      reply =
        Agent.get_and_update(agent, fn state ->
          {reply, rest} =
            case state.script do
              [reply | rest] ->
                {reply, rest}

              [] ->
                {PyJSON.object(status: 500, json: PyJSON.object(error: "script exhausted")), []}
            end

          {reply, %{state | script: rest, requests: [request | state.requests]}}
        end)

      if Object.get(reply, "gate"), do: wait_open(agent, 600)
      answer(conn, reply)
    end

    defp wait_open(_agent, 0), do: :ok

    defp wait_open(agent, n) do
      unless Agent.get(agent, & &1.open) do
        Process.sleep(50)
        wait_open(agent, n - 1)
      end
    end

    defp answer(conn, reply) do
      status = Object.get(reply, "status") || 200

      {type, data} =
        case Object.get(reply, "sse") do
          nil ->
            {"application/json", PyJSON.encode_spaced!(Object.get(reply, "json"))}

          chunks ->
            {"text/event-stream",
             Enum.map_join(chunks, "", &"data: #{PyJSON.encode_spaced!(&1)}\n\n") <>
               "data: [DONE]\n\n"}
        end

      conn
      |> Elixir.Plug.Conn.put_resp_header("content-type", type)
      |> Elixir.Plug.Conn.send_resp(status, data)
    end
  end
end
