defmodule ActorBox.Bash.API do
  @moduledoc """
  The routes of `bash_router.py`, at `/api/bash/...` (the server's own
  service) and at `/api/conversations/{runtime_conversation_id}/bash/...`
  (the conversation's, `runtime_router.py`): search, get and batch get of
  bash events, start and execute a command, clear the events, stop a
  command.

  Answers are `{:json, status, body}`.
  """

  alias ActorBox.{Bash, Body, IdleClock, PyJSON, Requests}
  alias ActorBox.Bash.Store
  alias ActorBox.Conversations.API, as: ConversationsAPI
  alias ActorBox.Conversations.{Events, Lifecycle}
  alias ActorBox.Files.Policy
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model

  @kinds ["BashCommand", "BashOutput"]
  @sort_orders ["TIMESTAMP", "TIMESTAMP_DESC"]

  ## Services

  @doc """
  The service a route uses: the server's (`nil`), or conversation
  `raw_id`'s, woken as `bind_local_conversation_runtime` wakes it (an
  invalid id is a 422 of its own, archived 410, unknown 404).
  `fun` gets the service and `endpoint_errors`' own result.
  """
  def with_service(nil, endpoint_errors, fun) do
    case endpoint_errors.() do
      {[], value} -> fun.(Bash.service(), value)
      {errors, _} -> Requests.unprocessable(errors)
    end
  end

  def with_service(raw_id, endpoint_errors, fun) do
    case ConversationsAPI.uuid(raw_id, ["path", "runtime_conversation_id"]) do
      # Only the path's error: the binding dependency fails first.
      {:error, errors} ->
        Requests.unprocessable(errors)

      {:ok, hex} ->
        bound =
          Lifecycle.with_woken(
            hex,
            fn dir, _cipher, entry ->
              working_dir = entry.stored |> Model.get("workspace") |> Model.get("working_dir")
              {:bound, Bash.conversation_service(Path.join(dir, hex), working_dir)}
            end,
            {:json, 404, %{detail: "Conversation not found"}}
          )

        case bound do
          {:bound, service} ->
            case endpoint_errors.() do
              {[], value} -> fun.(service, value)
              {errors, _} -> Requests.unprocessable(errors)
            end

          response ->
            response
        end
    end
  end

  ## GET .../bash_events/search

  @doc "The search's parameter errors and parameters."
  def search_params(query_string) do
    query = ConversationsAPI.query(query_string)

    params = [
      kind: literal(query, "kind__eq", @kinds),
      command_id: optional_uuid(query, "command_id__eq"),
      gte: Events.datetime_param(query, "timestamp__gte"),
      lt: Events.datetime_param(query, "timestamp__lt"),
      order_gt: optional_int(query, "order__gt"),
      sort_order: Events.enum_param(query, "sort_order", @sort_orders, "TIMESTAMP"),
      limit: Events.limit_param(query)
    ]

    errors =
      Enum.flat_map(params, fn
        {_, {:ok, _}} -> []
        {_, {:error, errors}} -> errors
      end)

    values = for {k, {:ok, v}} <- params, into: %{}, do: {k, v}
    {errors, Map.put(values, :page_id, last(query, "page_id"))}
  end

  @doc "`search_bash_events`."
  def search(service, p) do
    filters = %{
      kind: p[:kind],
      command_id: p[:command_id],
      gte: p[:gte] && Store.timestamp_name(p[:gte]),
      lt: p[:lt] && Store.timestamp_name(p[:lt]),
      order_gt: p[:order_gt]
    }

    {items, next} =
      Store.search(
        service.dir,
        filters,
        p.sort_order == "TIMESTAMP_DESC",
        p.page_id,
        p.limit,
        service.cipher
      )

    {:json, 200, PyJSON.object(items: items, next_page_id: next)}
  end

  ## GET .../bash_events/{event_id} and GET .../bash_events/

  @doc "`get_bash_event`."
  def get(service, event_id) do
    case Store.get(service.dir, event_id, service.cipher) do
      nil -> {:json, 404, %{detail: "Not Found"}}
      event -> {:json, 200, event}
    end
  end

  @doc "The batch's body errors and ids."
  def batch_params(body) do
    case Events.ids_body(body) do
      {:ok, ids} -> {[], ids}
      {:error, errors} -> {errors, nil}
    end
  end

  @doc "`batch_get_bash_events`."
  def batch(service, ids),
    do: {:json, 200, Enum.map(ids, &Store.get(service.dir, &1, service.cipher))}

  ## POST .../start_bash_command and .../execute_bash_command

  @doc "The request body's errors and the `ExecuteBashRequest`."
  def request_params(body) do
    case Body.validate("ExecuteBashRequest", body) do
      {:ok, fields} ->
        {[],
         PyJSON.object(
           command: field(fields, "command"),
           cwd: field(fields, "cwd"),
           timeout: field(fields, "timeout") || 300
         )}

      {:error, 422, out} ->
        {Object.get(out, "detail"), nil}

      {:error, status, out} ->
        {[], {:respond, {:json, status, out}}}
    end
  end

  defp field(%Object{} = o, key), do: Object.get(o, key)
  defp field(map, key) when is_map(map), do: Map.get(map, key)

  @doc "`start_bash_command`."
  def start(_service, {:respond, response}), do: response

  def start(service, request) do
    with :ok <- IdleClock.mark(),
         :ok <- cwd_inside(service, request) do
      {:ok, command, _pid} = Bash.start(service, request)
      {:json, 200, command}
    end
  end

  @doc "`execute_bash_command`: the command's output joined (`_collect_bash_output`)."
  def execute(_service, {:respond, response}), do: response

  def execute(service, request) do
    with :ok <- IdleClock.mark(),
         :ok <- cwd_inside(service, request) do
      {:ok, command, pid} = Bash.start(service, request)
      Bash.await(pid)
      id = Object.get(command, "id")

      outputs =
        service
        |> all_outputs(id, nil, [])
        |> Enum.sort_by(&Object.get(&1, "order"))

      case outputs do
        [] ->
          {:json, 200, Store.output(id, 0, exit_code: -1)}

        _ ->
          final = List.last(outputs)
          stdout = Enum.map_join(outputs, &(Object.get(&1, "stdout") || ""))
          stderr = Enum.map_join(outputs, &(Object.get(&1, "stderr") || ""))

          final =
            final
            |> Object.put("exit_code", Object.get(final, "exit_code") || -1)
            |> Object.put("stdout", if(stdout == "", do: nil, else: stdout))
            |> Object.put("stderr", if(stderr == "", do: nil, else: stderr))

          {:json, 200, final}
      end
    end
  end

  defp all_outputs(service, id, page_id, acc) do
    {items, next} =
      Store.search(
        service.dir,
        %{kind: "BashOutput", command_id: id},
        false,
        page_id,
        100,
        service.cipher
      )

    acc = acc ++ items
    if next, do: all_outputs(service, id, next, acc), else: acc
  end

  # _validate_cwd: with a default cwd (a conversation's workspace), a
  # given cwd must resolve inside it.
  defp cwd_inside(%{default_cwd: nil}, _request), do: :ok

  defp cwd_inside(service, request) do
    case Object.get(request, "cwd") do
      nil ->
        :ok

      cwd ->
        if Policy.relative_to?(
             Policy.resolve(Path.absname(cwd)),
             Policy.resolve(service.default_cwd)
           ),
           do: :ok,
           else: {:json, 422, %{detail: "cwd must be inside the conversation workspace"}}
    end
  end

  ## DELETE .../bash_events

  @doc "`clear_all_bash_events`."
  def clear(service), do: {:json, 200, PyJSON.object(cleared_count: Store.clear(service.dir))}

  ## POST .../bash_commands/{command_id}/stop

  @doc "The stop's path errors and command id."
  def stop_params(raw) do
    case ConversationsAPI.uuid(raw, ["path", "command_id"]) do
      {:ok, hex} -> {[], hex}
      {:error, errors} -> {errors, nil}
    end
  end

  @doc "`stop_bash_command`: idempotent for a finished command, 404 for an unknown one."
  def stop(service, id) do
    IdleClock.mark()

    cond do
      Bash.stop(service, id) ->
        {:json, 200, PyJSON.object(success: true)}

      Store.get(service.dir, id, service.cipher) != nil ->
        {:json, 200, PyJSON.object(success: true)}

      true ->
        {:json, 404, %{detail: "Not Found"}}
    end
  end

  ## Parameters

  defp last(query, name),
    do: Enum.reduce(query, nil, fn {k, v}, found -> if k == name, do: v, else: found end)

  defp literal(query, name, values) do
    case last(query, name) do
      nil ->
        {:ok, nil}

      raw ->
        if raw in values do
          {:ok, raw}
        else
          {init, [final]} = Enum.split(Enum.map(values, &"'#{&1}'"), -1)
          expected = Enum.join(init, ", ") <> " or " <> final

          {:error,
           [
             PyJSON.object(
               type: "literal_error",
               loc: ["query", name],
               msg: "Input should be " <> expected,
               input: raw,
               ctx: PyJSON.object(expected: expected)
             )
           ]}
        end
    end
  end

  defp optional_uuid(query, name) do
    case last(query, name) do
      nil -> {:ok, nil}
      raw -> ConversationsAPI.uuid(raw, ["query", name])
    end
  end

  defp optional_int(query, name) do
    case last(query, name) do
      nil ->
        {:ok, nil}

      raw ->
        case ActorBox.Lax.int(raw) do
          {:ok, n} ->
            {:ok, n}

          {:error, type, msg} ->
            {:error, [PyJSON.object(type: type, loc: ["query", name], msg: msg, input: raw)]}
        end
    end
  end
end
