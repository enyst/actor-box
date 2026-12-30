defmodule ActorBox.Conversations.Store do
  @moduledoc """
  Conversations on disk, read as the Python server's `ConversationService`
  reads them (`conversation_service.py`). Each conversation is a folder in
  `conversations_path` named by its id in 32 lower-case hex digits, holding

  - `meta.json`, the server's `StoredConversation` (title, tags, times,
    parent, metrics snapshot, client tools, ...), and
  - `base_state.json`, the SDK's `ConversationState` (agent, workspace,
    status, stats, secret registry, ...), with secrets encrypted under
    `OH_SECRET_KEY` (or redacted when there was no key);
  - `archived.json` once archived.

  `scan/2` is the startup scan (`_load_catalog_sync`): folders whose name is
  not exactly a hex id, and symlinks, are skipped; a folder whose
  `meta.json` cannot be read or validated (or names another id) is listed
  as broken metadata with its file's mtime, unless neither file exists.
  Only `execution_status` is read from `base_state.json` then.

  `info/4` composes a `ConversationInfo` (`_compose_conversation_info`):
  the state validated and dumped with `use_snapshot`, the metadata's fields
  laid over it, the reasoning effort the model offers, validated again as
  `ConversationInfo`. Validation goes through `ActorBox.Settings.Model`,
  generated from the SDK's models.
  """

  require Logger

  alias ActorBox.{Cipher, Config, PyDatetime, PyJSON}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model

  @statuses ~w(idle running paused waiting_for_confirmation finished error stuck deleting)

  @external_resource "priv/python/reasoning_effort.json"
  {:ok, effort} = PyJSON.decode(File.read!("priv/python/reasoning_effort.json"))
  @effort_levels Object.get(effort, "levels")
  @effort_models MapSet.new(Object.get(effort, "models"))

  @doc "The execution statuses, in `ConversationExecutionStatus` order."
  def statuses, do: @statuses

  @doc "The conversations directory, absolute (`conversations_path`, relative to the working directory)."
  def dir(config \\ Config.current()) do
    (config.extra["conversations_path"] || "workspace/conversations") |> Path.absname()
  end

  @doc "The cipher conversation secrets are read with, or nil."
  def cipher(config \\ Config.current()), do: Cipher.from_config(config)

  ## The startup scan

  @doc """
  `{records, broken}`, each in directory order. A record is `%{id:, stored:,
  status:, signature:, cache: nil}`; a broken entry a
  `BrokenConversationInfo` as a map.
  """
  def scan(dir, cipher) do
    File.mkdir_p(dir)

    names =
      case File.ls(dir) do
        {:ok, names} -> names
        {:error, _} -> []
      end

    Enum.reduce(names, {[], []}, fn name, {records, broken} ->
      path = Path.join(dir, name)

      cond do
        not hex_id?(name) or symlink?(path) ->
          {records, broken}

        true ->
          case load_one(path, name, cipher) do
            {:record, record} -> {[record | records], broken}
            {:broken, entry} -> {records, [entry | broken]}
            :skip -> {records, broken}
          end
      end
    end)
    |> then(fn {records, broken} -> {Enum.reverse(records), Enum.reverse(broken)} end)
  end

  # `UUID(name).hex == name`: 32 lower-case hex digits and nothing else.
  defp hex_id?(name), do: name =~ ~r/\A[0-9a-f]{32}\z/

  defp symlink?(path), do: match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path))

  defp load_one(path, id, cipher) do
    meta_file = Path.join(path, "meta.json")
    base_state = Path.join(path, "base_state.json")
    raw = File.read(meta_file)

    case stored(raw, id, cipher) do
      {:ok, stored} ->
        status = read_status(base_state)

        {:record,
         %{
           id: id,
           stored: stored,
           status: status || "idle",
           signature: if(status, do: state_signature(base_state)),
           cache: nil
         }}

      :error ->
        case signature(meta_file) || signature(base_state) do
          nil ->
            :skip

          {mtime_ns, _size} ->
            Logger.warning("Unreadable conversation metadata: #{dashed(id)}")
            timestamp = PyDatetime.from_ns(mtime_ns)

            {:broken,
             %{
               id: id,
               title: broken_title(raw),
               created_at: timestamp,
               updated_at: timestamp,
               tags: %Object{},
               reason: "metadata"
             }}
        end
    end
  end

  @doc """
  The folder's `meta.json` read again: `{:ok, stored}` or `:error`. Used
  when a conversation is loaded, since another server may have rewritten
  it since the catalog was read.
  """
  def read_stored(dir, id, cipher),
    do: stored(File.read(Path.join([dir, id, "meta.json"])), id, cipher)

  # StoredConversation.model_validate_json(raw, context=cipher_context(...)),
  # and its id must be the folder's.
  defp stored({:ok, raw}, id, cipher) do
    with {:ok, data} <- PyJSON.decode(raw),
         {:ok, stored} <- Model.validate("StoredConversation", data, %{cipher: cipher}),
         true <- hex(Model.get(stored, "id")) == id do
      {:ok, stored}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp stored({:error, _}, _id, _cipher), do: :error

  # json.loads(raw): a title that is a string, when the text is an object.
  defp broken_title({:ok, raw}) do
    case PyJSON.decode(raw) do
      {:ok, %Object{} = data} ->
        case Object.get(data, "title") do
          title when is_binary(title) -> title
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp broken_title(_), do: nil

  @doc """
  `_read_execution_status_sync`: only `execution_status` (default `idle`)
  from the state's JSON, or nil when the file cannot be read or the value is
  not a status.
  """
  def read_status(path) do
    with {:ok, raw} <- File.read(path),
         {:ok, %Object{} = payload} <- PyJSON.decode(raw),
         status when status in @statuses <- Object.get(payload, "execution_status", "idle") do
      status
    else
      _ -> nil
    end
  end

  @doc """
  `(st_mtime_ns, st_size)` of a path (following links), or nil. Erlang
  reports whole seconds, so the nanoseconds are those seconds'.
  """
  def signature(path) do
    case File.stat(path, time: :posix) do
      {:ok, stat} -> {stat.mtime * 1_000_000_000, stat.size}
      {:error, _} -> nil
    end
  end

  @doc """
  The cache key of a saved state. Python keys it by `(st_mtime_ns,
  st_size)`; Erlang's mtime has whole seconds, so two same-size writes in
  one second would look unchanged. The content's digest stands in for the
  missing nanoseconds: any change to the bytes changes the key.
  """
  def state_signature(path) do
    with {:ok, stat} <- File.stat(path, time: :posix),
         {:ok, raw} <- File.read(path) do
      {stat.mtime * 1_000_000_000, stat.size, :crypto.hash(:sha256, raw)}
    else
      {:error, _} -> nil
    end
  end

  @doc "Whether the conversation is archived (`archived.json` exists)."
  def archived?(dir, id), do: File.exists?(Path.join([dir, id, "archived.json"]))

  ## Composing ConversationInfo

  @doc """
  The conversation's `ConversationInfo` model, `nil` without a state file,
  or `:error` when the state cannot be read or validated (a broken state).
  """
  def info(dir, record, children, cipher) do
    path = Path.join([dir, record.id, "base_state.json"])

    case File.read(path) do
      {:error, :enoent} ->
        nil

      {:error, _} ->
        :error

      {:ok, raw} ->
        with {:ok, data} <- PyJSON.decode(raw),
             {:ok, state} <- Model.validate("ConversationState", data, %{cipher: cipher}),
             {:ok, info} <- compose(record.stored, state, children) do
          info
        else
          _ -> :error
        end
    end
  rescue
    # A shape the ported models do not cover: listed as a broken state
    # rather than failing the whole page.
    error ->
      Logger.warning(
        "Cannot compose conversation #{dashed(record.id)}: #{Exception.message(error)}"
      )

      :error
  catch
    # A value the state's validators reject in a way Python raises too.
    {:abort, _} -> :error
  end

  @doc "`_compose_conversation_info(stored, state, children)`: `{:ok, info}` or an error."
  def compose(stored, state, children) do
    agent = Model.get(state, "agent")
    agent_state = Model.get(state, "agent_state")
    hint = fn key -> Object.get(agent_state, key) end

    {current_model_id, available_models, current_effort, available_efforts} =
      if agent.name == "ACPAgent" do
        effort =
          if Object.has_key?(agent_state, "acp_current_effort"),
            do: hint.("acp_current_effort"),
            else: Model.get(agent, "acp_effort")

        {truthy(hint.("acp_current_model_id")) || Model.get(agent, "acp_model"),
         truthy(hint.("acp_available_models")) || [], effort,
         truthy(hint.("acp_available_efforts")) || []}
      else
        llm = Model.get(agent, "llm")

        # A router: its pinned route's LLM; automatic routing has none.
        llm =
          case llm do
            %Model{name: "RouterLLM"} ->
              selection = Model.get(llm, "selection")

              if Model.get(selection, "mode") == "manual",
                do:
                  llm
                  |> Model.get("llms_for_routing")
                  |> Object.get(Model.get(selection, "manual_route_name"))

            other ->
              other
          end

        values = if match?(%Model{name: "LLM"}, llm), do: available_efforts(llm), else: []
        current = if values != [], do: Model.get(llm, "reasoning_effort")

        {truthy(hint.("acp_current_model_id")), truthy(hint.("acp_available_models")) || [],
         current, Enum.map(values, &PyJSON.object(value: &1))}
      end

    fields = state |> Model.dump(:redact) |> snapshot_stats()

    input =
      Object.put(fields, "tags", Model.get(stored, "tags"))
      |> put_all(
        title: Model.get(stored, "title"),
        metrics: Model.get(stored, "metrics"),
        created_at: Model.get(stored, "created_at"),
        updated_at: Model.get(stored, "updated_at"),
        forked_from_conversation_id: Model.get(stored, "forked_from_conversation_id"),
        forked_from_event_id: Model.get(stored, "forked_from_event_id"),
        parent_conversation_id: Model.get(stored, "parent_conversation_id"),
        sub_conversation_ids: children,
        current_model_id: current_model_id,
        available_models: available_models,
        current_effort: current_effort,
        available_efforts: available_efforts,
        supports_runtime_model_switch:
          ActorBox.Settings.Validators.truthy?(hint.("acp_supports_runtime_model_switch")),
        client_tools: Model.get(stored, "client_tools"),
        tool_module_qualnames: Model.get(stored, "tool_module_qualnames"),
        launched_agent_profile: Model.get(stored, "launched_agent_profile")
      )

    Model.validate("ConversationInfo", input)
  end

  defp put_all(object, pairs),
    do: Enum.reduce(pairs, object, fn {k, v}, acc -> Object.put(acc, to_string(k), v) end)

  defp truthy(value), do: if(ActorBox.Settings.Validators.truthy?(value), do: value)

  @doc """
  ConversationStats with context `use_snapshot`, on a dumped state: each
  usage's Metrics as its MetricsSnapshot (`exclude_none: true` leaves out
  its null fields, as a dump with `exclude_none=True` does).
  """
  def snapshot_stats(fields, opts \\ []) do
    stats = Object.get(fields, "stats")
    usage = Object.get(stats, "usage_to_metrics")

    snapshots =
      Enum.map(usage.pairs, fn {usage_id, metrics} ->
        {usage_id,
         PyJSON.object(
           model_name: Object.get(metrics, "model_name"),
           accumulated_cost: Object.get(metrics, "accumulated_cost"),
           max_budget_per_task: Object.get(metrics, "max_budget_per_task"),
           accumulated_token_usage: Object.get(metrics, "accumulated_token_usage"),
           cost_by_currency: Object.get(metrics, "cost_by_currency")
         )
         |> then(fn snapshot ->
           if opts[:exclude_none],
             do: %Object{pairs: Enum.reject(snapshot.pairs, fn {_, v} -> v == nil end)},
             else: snapshot
         end)}
      end)

    Object.put(fields, "stats", Object.put(stats, "usage_to_metrics", %Object{pairs: snapshots}))
  end

  # LLM.available_reasoning_efforts(): the levels (and a custom current one)
  # when the model offers an effort setting. Whether it does is the SDK's
  # answer recorded per model name (priv/python/reasoning_effort.json); an
  # explicit `supports_reasoning_effort` capability override wins.
  @doc "`LLM.available_reasoning_efforts()`: the levels a model offers ([] when none)."
  def available_efforts(%Model{name: "LLM"} = llm) do
    overrides = Model.get(llm, "capability_overrides")

    supported =
      case Object.get(overrides, "supports_reasoning_effort") do
        value when is_boolean(value) ->
          value

        _ ->
          name = Model.get(llm, "model_canonical_name") || Model.get(llm, "model")
          MapSet.member?(@effort_models, name)
      end

    current = Model.get(llm, "reasoning_effort")

    cond do
      not supported -> []
      current not in [nil, ""] and current not in @effort_levels -> @effort_levels ++ [current]
      true -> @effort_levels
    end
  end

  def available_efforts(_llm), do: []

  ## The read-side transformations of the routes

  @doc """
  `trim_conversation_response_skills`: `agent.agent_context.skills` set to
  `[]` (the routes' default, `include_skills=false`).
  """
  def trim_skills(info) do
    agent = Model.get(info, "agent")

    case Model.get(agent, "agent_context") do
      %Model{} = context ->
        if Model.get(context, "skills") == [],
          do: info,
          else:
            Model.put(
              info,
              "agent",
              Model.put(agent, "agent_context", Model.put(context, "skills", []))
            )

      _ ->
        info
    end
  end

  @doc """
  `hide_llm_headers`: for a reader, every LLM in the conversation without
  its `extra_headers`.
  """
  def hide_llm_headers(%Model{} = model) do
    model = %{model | fields: Enum.map(model.fields, fn {k, v} -> {k, hide_llm_headers(v)} end)}

    if model.name in ["LLM"] and
         ActorBox.Settings.Validators.truthy?(Model.get(model, "extra_headers")),
       do: Model.put(model, "extra_headers", nil),
       else: model
  end

  def hide_llm_headers(%Object{pairs: pairs}),
    do: %Object{pairs: Enum.map(pairs, fn {k, v} -> {k, hide_llm_headers(v)} end)}

  def hide_llm_headers(list) when is_list(list), do: Enum.map(list, &hide_llm_headers/1)
  def hide_llm_headers(value), do: value

  ## Ids

  @doc "A dashed UUID or hex id as 32 lower-case hex digits."
  def hex(id), do: String.replace(id, "-", "")

  @doc "32 hex digits as a dashed UUID."
  def dashed(<<a::binary-8, b::binary-4, c::binary-4, d::binary-4, e::binary-12>>),
    do: Enum.join([a, b, c, d, e], "-")

  def dashed(id), do: id
end
