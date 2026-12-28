defmodule ActorBox.BashHTTPTest do
  # test/fixtures/bash_http.json is the Python server's answers to the bash
  # routes and the bash socket (scripts/fixtures/gen_bash_http.py). Each
  # scenario runs its steps on a fresh temporary root (`{root}`) and
  # requires the same status and JSON body, normalized as the recorder
  # normalizes: ids as `<id:N>` by first appearance, `timestamp` values as
  # `<ts>`, an event file name's time as `<tsname>`; then the same bash
  # events folder (names, encrypted or not).
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import Plug.Test

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Test.WsClient

  @fixture_path "test/fixtures/bash_http.json"
  @external_resource @fixture_path

  {:ok, fixture} = PyJSON.decode(File.read!(@fixture_path))
  @session_key Object.get(fixture, "session_key")
  @secret_key Object.get(fixture, "secret_key")
  @workspace "srv/workspace"
  @fixed_ids ~w(c0ffee0b000040008000000000000001 c0ffee0b000040008000000000000002)
  @env_names ~w(HOME OH_PERSISTENCE_DIR OPENHANDS_AGENT_SERVER_CONFIG_PATH)

  setup do
    previous = ActorBox.Config.current()
    env = Map.new(@env_names, &{&1, System.get_env(&1)})

    on_exit(fn ->
      ActorBox.Config.put(previous)
      ActorBox.Conversations.Catalog.reset()
      ActorBox.Conversations.Loaded.reset()

      for {name, value} <- env,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
    end)

    pid =
      start_supervised!(
        {Bandit, plug: ActorBox.Router, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    %{port: port}
  end

  for scenario <- Object.get(fixture, "scenarios") do
    @scenario scenario
    test "the Python server's answers: #{Object.get(scenario, "name")}", %{port: port} do
      replay(@scenario, port)
    end
  end

  @tag :python
  @tag timeout: 600_000
  test "live: a fresh Python recording replays the same on actor-box", %{port: port} do
    python = System.get_env("ACTOR_BOX_PYTHON") || flunk("set ACTOR_BOX_PYTHON")

    {out, 0} =
      System.cmd(
        "sh",
        [
          "-c",
          ~s("$0" -I "$1" 2>/dev/null),
          python,
          Path.expand("scripts/fixtures/gen_bash_http.py")
        ],
        cd: System.tmp_dir!(),
        env: [{"OPENHANDS_SUPPRESS_BANNER", "1"}]
      )

    {:ok, live} = PyJSON.decode(out)
    for scenario <- Object.get(live, "scenarios"), do: replay(scenario, port)
  end

  defp replay(scenario, port) do
    tmp = Path.join(System.tmp_dir!(), "qa-bash-#{Base.encode16(:crypto.strong_rand_bytes(6))}")
    File.mkdir_p!(tmp)
    root = ActorBox.Static.realpath(tmp)
    workspace = Path.join(root, @workspace)
    File.mkdir_p!(Path.join(workspace, "project/sub"))
    File.write!(Path.join(workspace, "project/file.txt"), "not a folder\n")
    bash_dir = Path.join(workspace, "bash_events")

    for {name, text} <- Object.get(scenario, "legacy_files").pairs do
      File.mkdir_p!(bash_dir)
      File.write!(Path.join(bash_dir, name), text)
    end

    System.put_env("HOME", Path.join(root, "home"))
    System.put_env("OH_PERSISTENCE_DIR", Path.join(workspace, ".openhands"))
    System.put_env("OPENHANDS_AGENT_SERVER_CONFIG_PATH", Path.join(workspace, "config.json"))

    env =
      %{
        "OH_CONVERSATIONS_PATH" => Path.join(workspace, "conversations"),
        "OH_BASH_EVENTS_DIR" => bash_dir,
        "OH_WORKSPACE_ROOT" => workspace,
        "OH_CONVERSATION_WORKTREE_ROOT" => Path.join(workspace, "worktrees")
      }
      |> Map.merge(
        if Object.get(scenario, "encrypted"), do: %{"OH_SECRET_KEY" => @secret_key}, else: %{}
      )

    # The session key in the config file, as the recorder passes it: in
    # the environment it would also become the secret key.
    config_path = Path.join(workspace, "config.json")
    File.write!(config_path, JSON.encode!(%{"session_api_keys" => [@session_key]}))
    ActorBox.Config.put(ActorBox.Config.load(env, config_path))

    ids = %{seen: %{}, real: %{}, last: ""}

    {ids, _responses} =
      Object.get(scenario, "steps")
      |> Enum.reduce({ids, []}, fn step, {ids, responses} ->
        run_step(step, ids, responses, root, port)
      end)

    files =
      case File.ls(bash_dir) do
        {:ok, names} ->
          names
          |> Enum.sort()
          |> Enum.map_reduce(ids, fn name, ids ->
            {norm, ids} = norm_text(Regex.replace(~r/^\d{20}_/, name, "<tsname>_"), ids)
            data = File.read!(Path.join(bash_dir, name))
            {PyJSON.object(name: norm, encrypted: String.starts_with?(data, "gAAAAA")), ids}
          end)
          |> elem(0)

        {:error, _} ->
          []
      end

    assert files == Object.get(scenario, "files_after")
    File.rm_rf!(root)
  end

  defp run_step(step, ids, responses, root, port) do
    name = Object.get(step, "name")

    cond do
      wait = Object.get(step, "wait") ->
        wait_for(
          resolve(wait, ids, root),
          resolve(Object.get(step, "base", "/api/bash"), ids, root)
        )

        {ids, responses ++ [nil]}

      query = Object.get(step, "socket") ->
        {frames, ids} = socket(step, query, ids, root, port)
        assert {name, frames} == {name, Object.get(step, "frames_out")}
        {ids, responses ++ [nil]}

      true ->
        path = resolve(Object.get(step, "path"), ids, root)

        path =
          case Object.fetch(step, "page_from") do
            {:ok, i} ->
              page = responses |> Enum.at(i) |> Object.get("next_page_id")
              path <> if(String.contains?(path, "?"), do: "&", else: "?") <> "page_id=" <> page

            :error ->
              path
          end

        body = if b = Object.get(step, "body"), do: resolve(b, ids, root)
        method = Object.get(step, "method") |> String.downcase() |> String.to_atom()

        conn =
          Object.get(step, "headers", %Object{}).pairs
          |> Enum.reduce(conn(method, path, body), fn {k, v}, c ->
            Plug.Conn.put_req_header(c, String.downcase(k), v)
          end)
          |> Plug.Conn.put_req_header("x-session-api-key", @session_key)
          |> ActorBox.Router.call([])

        assert conn.status == Object.get(step, "status"),
               "#{name}: status #{conn.status} #{conn.resp_body}"

        {:ok, data} = PyJSON.decode(conn.resp_body)

        ids =
          if is_struct(data, Object) and Object.get(data, "kind") == "BashCommand",
            do: %{ids | last: Object.get(data, "id")},
            else: ids

        ids =
          if Object.get(step, "setup") do
            ids
          else
            {norm, ids} = normalize(data, ids, root, nil)
            expected = expand(Object.get(step, "response"))

            assert norm == expected,
                   "#{name}: body #{inspect(conn.resp_body, limit: 400, printable_limit: 600)}"

            ids
          end

        if pause = Object.get(step, "pause"), do: Process.sleep(round(pause * 1000))
        {ids, responses ++ [data]}
    end
  end

  defp wait_for(command, base) do
    Enum.find_value(1..200, fn _ ->
      conn =
        conn(:get, base <> "/bash_events/search?kind__eq=BashOutput&command_id__eq=" <> command)
        |> Plug.Conn.put_req_header("x-session-api-key", @session_key)
        |> ActorBox.Router.call([])

      {:ok, page} = PyJSON.decode(conn.resp_body)

      if Enum.any?(Object.get(page, "items"), &(Object.get(&1, "exit_code") != nil)),
        do: true,
        else: Process.sleep(50) && nil
    end) || flunk("command did not finish: #{command}")
  end

  defp socket(step, query, ids, root, port) do
    {101, socket} =
      WsClient.connect(port, "/sockets/bash-events" <> query, [
        {"X-Session-API-Key", @session_key}
      ])

    for frame <- Object.get(step, "send", []) do
      case frame do
        %Object{} -> WsClient.send_binary(socket, Object.get(frame, "bytes"))
        text -> WsClient.send_text(socket, resolve(text, ids, root))
      end
    end

    {frames, ids} =
      Enum.map_reduce(1..Object.get(step, "expect", 0)//1, ids, fn _, ids ->
        {:text, text} = WsClient.recv(socket, 5000)
        {:ok, data} = PyJSON.decode(text)
        normalize(data, ids, root, nil)
      end)

    assert WsClient.recv(socket, 500) == :timeout, "#{Object.get(step, "name")}: no more frames"
    :gen_tcp.close(socket)
    {frames, ids}
  end

  ## Normalizing, as the recorder does

  defp resolve(text, ids, root) do
    text = text |> String.replace("{root}", root) |> String.replace("{last}", ids.last)

    text =
      Regex.replace(~r/\{dashed:(\d+)\}/, text, fn _, n ->
        dashed(ids.real[String.to_integer(n)])
      end)

    Regex.replace(~r/\{id:(\d+)\}/, text, fn _, n -> ids.real[String.to_integer(n)] end)
  end

  defp dashed(<<a::binary-8, b::binary-4, c::binary-4, d::binary-4, e::binary-12>>),
    do: Enum.join([a, b, c, d, e], "-")

  defp normalize(%Object{pairs: pairs}, ids, root, _key) do
    {pairs, ids} =
      Enum.map_reduce(pairs, ids, fn {k, v}, ids ->
        {v, ids} = normalize(v, ids, root, k)
        {{k, v}, ids}
      end)

    {%Object{pairs: pairs}, ids}
  end

  defp normalize(list, ids, root, _key) when is_list(list),
    do: Enum.map_reduce(list, ids, &normalize(&1, &2, root, nil))

  defp normalize(text, ids, _root, "timestamp") when is_binary(text), do: {"<ts>", ids}

  defp normalize(text, ids, root, key) when is_binary(text) do
    text = String.replace(text, root, "{root}")

    text =
      if key == "next_page_id", do: Regex.replace(~r/^\d{20}_/, text, "<tsname>_"), else: text

    norm_text(text, ids)
  end

  defp normalize(value, ids, _root, _key), do: {value, ids}

  @id ~r/(?<![0-9a-f])[0-9a-f]{8}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{12}(?![0-9a-f])/

  defp norm_text(text, ids) do
    matches = Regex.scan(@id, text) |> List.flatten()

    ids =
      Enum.reduce(matches, ids, fn m, ids ->
        hex = String.replace(m, "-", "")

        if hex in @fixed_ids or Map.has_key?(ids.seen, hex) do
          ids
        else
          n = map_size(ids.seen) + 1
          %{ids | seen: Map.put(ids.seen, hex, n), real: Map.put(ids.real, n, hex)}
        end
      end)

    text =
      Regex.replace(@id, text, fn m ->
        hex = String.replace(m, "-", "")
        if hex in @fixed_ids, do: m, else: "<id:#{ids.seen[hex]}>"
      end)

    {text, ids}
  end

  # `"<key>_repeat": {prefix, unit, count, suffix}` back to the long string.
  defp expand(%Object{pairs: pairs}) do
    %Object{
      pairs:
        Enum.map(pairs, fn
          {key, %Object{} = v} ->
            if String.ends_with?(key, "_repeat") and Object.has_key?(v, "unit") do
              {String.replace_suffix(key, "_repeat", ""),
               Object.get(v, "prefix") <>
                 String.duplicate(Object.get(v, "unit"), Object.get(v, "count")) <>
                 Object.get(v, "suffix")}
            else
              {key, expand(v)}
            end

          {key, v} ->
            {key, expand(v)}
        end)
    }
  end

  defp expand(list) when is_list(list), do: Enum.map(list, &expand/1)
  defp expand(value), do: value
end
