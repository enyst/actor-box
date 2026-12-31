defmodule ActorBox.Test.FakeLLM do
  @moduledoc """
  The scripted OpenAI-compatible server of
  `scripts/fixtures/gen_agent_run_http.py`, in Elixir: each
  `POST /v1/chat/completions` is recorded (method, path, the headers in
  `@headers`, the body text) and answered with the next reply of the
  script: `{"json": body}`, `{"raw": text}` (sent as is) or `{"sse": [chunk]}` (server-sent events ending
  with `data: [DONE]`), with an optional `status`; a reply with
  `"gate": true` is held until `release/1`. `{"sse_steps": [step]}` streams
  as it goes: a step is a chunk, sent at once, or `"wait"`, which holds the
  stream until `release/1` (each wait takes its own release). An exhausted
  script answers 500.

  Title requests (the automatic title's, told apart by their system
  prompt) are answered from a script of their own (`start/2`) and listed
  apart (`title_requests/1`); a reply with `"after_agent": true` is held
  until the first agent request has come. Requests under `/worker/` (a
  worker's base URL `{llm}/worker/v1`) have a script of their own too
  (`worker_requests/1`).
  """

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  @headers ~w(content-type accept authorization http-referer x-title x-litellm-session-id)
  @title_mark "generates concise, descriptive titles"

  @doc """
  Start a server with `script` (a list of reply objects) and the title
  requests' `title_script`: `%{url:, agent:, pid:}`.
  """
  def start(script, title_script \\ [], worker_script \\ []) do
    {:ok, agent} =
      Agent.start(fn ->
        %{
          script: script,
          requests: [],
          title_script: title_script,
          title_requests: [],
          worker_script: worker_script,
          worker_requests: [],
          open: false
        }
      end)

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

  @doc """
  Also serve the recorder's fake credential gate on the Unix socket `path`
  (`FakeGate`): `POST /mint` answers the next of the `mint` replies (by
  default the lease `lease/0`), `POST /openai/v1/chat/completions` the next
  reply of the model's script; both are recorded with the model's requests,
  their paths marked `gate:`, and answered with `X-OpenHands-Gate: 1`
  unless the reply says `"no_gate_header": true`.
  """
  def start_gate(%{agent: agent} = fake, path, mint) do
    File.rm(path)
    Agent.update(agent, &Map.put(&1, :mint, mint))

    {:ok, pid} =
      Bandit.start_link(
        plug: {__MODULE__.Plug, {:gate, agent}},
        ip: {:local, path},
        port: 0,
        startup_log: false
      )

    Map.put(fake, :gate, {pid, path})
  end

  @doc "The lease the fake gate mints."
  def lease, do: "ohs1_LeaseLeaseLeaseLeaseLeaseLeaseLeaseLeaseLea"

  @doc "Stop the server."
  def stop(%{agent: agent, pid: pid} = fake) do
    with {gate, path} <- Map.get(fake, :gate) do
      Supervisor.stop(gate)
      File.rm(path)
    end

    Supervisor.stop(pid)
    Agent.stop(agent)
  end

  @doc "Let held replies go."
  def release(%{agent: agent}), do: Agent.update(agent, &%{&1 | open: true})

  @doc "The requests so far, in order: `%{method:, path:, headers: [{k, v}], body:}`."
  def requests(%{agent: agent}), do: Agent.get(agent, &Enum.reverse(&1.requests))

  @doc "The title requests so far, in order, as `requests/1` lists them."
  def title_requests(%{agent: agent}), do: Agent.get(agent, &Enum.reverse(&1.title_requests))

  @doc "The worker lane's requests (paths under `/worker/`), as `requests/1` lists them."
  def worker_requests(%{agent: agent}), do: Agent.get(agent, &Enum.reverse(&1.worker_requests))

  @doc false
  def headers, do: @headers

  @doc false
  def title_mark, do: @title_mark

  defmodule Plug do
    @moduledoc false
    @behaviour Elixir.Plug

    alias ActorBox.Test.FakeLLM

    @lookups %{
      "/secret/remote" => "tok-remote-888",
      "/secret/latin" => {"text/plain; charset=iso-8859-1", <<"caf", 0xE9, "-latin">>},
      "/secret/euro" => {"text/plain; charset=windows-1252", <<0x80, "-euro-", 0x93, "q", 0x94>>},
      "/secret/bad" => {"text/plain", <<"bad-", 0xFF, "-utf8-", 0xE2, 0x82>>}
    }

    @impl true
    def init(agent), do: agent

    @impl true
    def call(conn, {:gate, agent}) do
      {:ok, body, conn} = Elixir.Plug.Conn.read_body(conn, length: 100_000_000)

      headers =
        for name <- FakeLLM.headers(),
            value <- Elixir.Plug.Conn.get_req_header(conn, name),
            do: {name, value}

      request = %{
        method: conn.method,
        path: "gate:" <> conn.request_path,
        headers: headers,
        body: body
      }

      mint? = conn.request_path == "/mint"

      reply =
        Agent.get_and_update(agent, fn state ->
          key = if mint?, do: :mint, else: :script

          {reply, rest} =
            case Map.get(state, key) || [] do
              [reply | rest] ->
                {reply, rest}

              [] when mint? ->
                {PyJSON.object(text: FakeLLM.lease()), []}

              [] ->
                {PyJSON.object(status: 500, json: PyJSON.object(error: "script exhausted")), []}
            end

          {reply, state |> Map.put(key, rest) |> Map.update!(:requests, &[request | &1])}
        end)

      conn =
        if Object.get(reply, "no_gate_header"),
          do: conn,
          else: Elixir.Plug.Conn.put_resp_header(conn, "x-openhands-gate", "1")

      answer(conn, reply)
    end

    # A LookupSecret's URL (the recorder's LOOKUPS), else 404.
    def call(%{method: "GET"} = conn, agent) do
      headers =
        for name <- FakeLLM.headers() ++ ["x-api-key"],
            value <- Elixir.Plug.Conn.get_req_header(conn, name),
            do: {name, value}

      request = %{method: "GET", path: conn.request_path, headers: headers, body: ""}
      Agent.update(agent, &Map.update!(&1, :requests, fn rs -> [request | rs] end))

      case Map.fetch(@lookups, conn.request_path) do
        {:ok, {type, data}} ->
          conn
          |> Elixir.Plug.Conn.put_resp_header("content-type", type)
          |> Elixir.Plug.Conn.send_resp(200, data)

        {:ok, text} ->
          answer(conn, PyJSON.object(text: text))

        :error ->
          answer(conn, PyJSON.object(status: 404, text: "no such secret"))
      end
    end

    def call(conn, agent) do
      {:ok, body, conn} = Elixir.Plug.Conn.read_body(conn, length: 100_000_000)

      headers =
        for name <- FakeLLM.headers(),
            value <- Elixir.Plug.Conn.get_req_header(conn, name),
            do: {name, value}

      request = %{method: conn.method, path: conn.request_path, headers: headers, body: body}

      {script, requests} =
        cond do
          String.contains?(body, FakeLLM.title_mark()) -> {:title_script, :title_requests}
          String.starts_with?(conn.request_path, "/worker/") -> {:worker_script, :worker_requests}
          true -> {:script, :requests}
        end

      reply =
        Agent.get_and_update(agent, fn state ->
          {reply, rest} =
            case Map.fetch!(state, script) do
              [reply | rest] ->
                {reply, rest}

              [] ->
                {PyJSON.object(status: 500, json: PyJSON.object(error: "script exhausted")), []}
            end

          state = Map.put(state, script, rest)
          {reply, Map.update!(state, requests, &[request | &1])}
        end)

      if Object.get(reply, "after_agent"), do: wait_agent(agent, 600)

      if Object.get(reply, "gate"), do: wait_open(agent, 600)

      case Object.get(reply, "sse_steps") do
        nil -> answer(conn, reply)
        steps -> stream(conn, steps, agent)
      end
    end

    defp stream(conn, steps, agent) do
      conn =
        conn
        |> Elixir.Plug.Conn.put_resp_header("content-type", "text/event-stream")
        |> Elixir.Plug.Conn.send_chunked(200)

      for step <- steps do
        if step == "wait" do
          wait_open(agent, 600)
          Agent.update(agent, &%{&1 | open: false})
        else
          {:ok, _} = Elixir.Plug.Conn.chunk(conn, "data: #{PyJSON.encode_spaced!(step)}\n\n")
        end
      end

      {:ok, _} = Elixir.Plug.Conn.chunk(conn, "data: [DONE]\n\n")
      conn
    end

    defp wait_agent(_agent, 0), do: :ok

    defp wait_agent(agent, n) do
      if Agent.get(agent, & &1.requests) == [] do
        Process.sleep(10)
        wait_agent(agent, n - 1)
      end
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
        if is_binary(Object.get(reply, "text")),
          do: {"text/plain", Object.get(reply, "text")},
          else: body(reply)

      conn
      |> Elixir.Plug.Conn.put_resp_header("content-type", type)
      |> Elixir.Plug.Conn.send_resp(status, data)
    end

    defp body(reply) do
      case {Object.get(reply, "sse"), Object.get(reply, "raw")} do
        {nil, raw} when is_binary(raw) ->
          {"application/json", raw}

        {nil, nil} ->
          {"application/json", PyJSON.encode_spaced!(Object.get(reply, "json"))}

        {chunks, _} ->
          {"text/event-stream",
           Enum.map_join(chunks, "", &"data: #{PyJSON.encode_spaced!(&1)}\n\n") <>
             "data: [DONE]\n\n"}
      end
    end
  end
end
