defmodule ActorBox.Conversations.Lifecycle do
  @moduledoc """
  The write routes of a conversation's life, as the Python server's
  `conversation_router.py` and `ConversationService` answer them:

  - `POST /api/conversations`: create one (201), or answer for the
    existing one with that id (200; 410 once archived). The agent is
    launched as `ActorBox.Conversations.Launch` builds it; `meta.json`
    (the `StoredConversation`) and `base_state.json` (the
    `ConversationState`) are written, the workspace made and `git init`ed.
    An `initial_message` is delivered and a run started
    (`ActorBox.Conversations.Run`); an agent the port cannot run yet
    answers 501 before anything is written.
  - `PATCH /api/conversations/{id}`: title, tags, budget. `meta.json` is
    saved with a new `updated_at` every time; a tag or budget change saves
    the state and logs a `ConversationStateUpdateEvent`.
  - `DELETE /api/conversations/{id}`: the folder removed; children keep
    their dangling `parent_conversation_id`.
  - `POST /api/conversations/{id}/archive`: a loaded conversation is paused
    first (state update and `PauseEvent`), then `archived.json` written.
  - `GET /api/conversations/{id}/agent_final_response`: the agent's last
    finish message or reply on the active branch.

  A conversation is loaded (`ActorBox.Conversations.Loaded`) once created
  here or woken by a write, as Python's `EventService` is. Each write owns
  the folder's lease (`ActorBox.Conversations.Lease`) while it runs; a
  folder another live server owns is not found (409 for an archive).
  """

  require Logger

  alias ActorBox.{Config, FileLock, PyDatetime, PyJSON, Requests}

  alias ActorBox.Conversations.{
    API,
    Catalog,
    EventLog,
    Events,
    Launch,
    Lease,
    Loaded,
    Run,
    Sender,
    Store,
    Worktree
  }

  alias ActorBox.Conversations.Subscribers
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model
  alias ActorBox.Settings.Store, as: SettingsStore

  @archived "Conversation is archived; its history is read-only"
  @not_running "This conversation is not running. Its history can still be read."
  @board_tags ~w(resolved resolvenote turn ask)
  @not_stored ~w(agent agent_settings agent_profile_id agent_launch_additions max_budget_per_run conversation_runtime container)

  ## POST /api/conversations

  @doc """
  `start_conversation`. `headers` are the request's, lower-cased names;
  `author` the `MessageAuthor` its first message shows (`Auth.author/1`).
  """
  def create(body, query_string, headers, author \\ nil) do
    query = API.query(query_string)
    include = API.bool_param(query, "include_skills", false)

    case {include, Requests.body("StartConversationRequest", body)} do
      {_, {:error, response}} ->
        response

      {{:ok, include}, {:ok, request}} ->
        start(request, body, include, headers, author)

      {include, request} ->
        query_errors = with {:error, errors} <- include, do: errors
        body_errors = with {:errors, errors} <- request, do: errors
        Requests.unprocessable(only_errors(query_errors) ++ only_errors(body_errors))
    end
  end

  defp only_errors(errors) when is_list(errors), do: errors
  defp only_errors(_), do: []

  defp start(request, body, include, headers, author) do
    with :ok <- local_runtime(request),
         :ok <- refuse_server_owned_tags(Model.get(request, "tags")),
         {:ok, request} <- observability_headers(request, body, headers) do
      {dir, cipher, catalog} = API.catalog()
      hex = conversation_hex(request)

      if Map.has_key?(catalog.records, hex) do
        reuse(dir, cipher, catalog, hex, include)
      else
        # Admission first (RunSlot.acquire): a full server creates nothing;
        # the first run shares the slot.
        case ActorBox.Conversations.RunSlots.with_slot(fn ->
               create_new(request, hex, dir, cipher, catalog, include, author)
             end) do
          {:ok, response} -> response
          :full -> detail(429, ActorBox.Conversations.Run.run_limit())
        end
      end
    end
  end

  defp local_runtime(request) do
    if Model.get(request, "conversation_runtime") in [nil, "local"],
      do: :ok,
      else: detail(422, "This server only runs local conversations")
  end

  # _refuse_server_owned_tags: only a project's coordinator starts its
  # conversations; with the inbox on the attention tags are the server's.
  defp refuse_server_owned_tags(nil), do: :ok

  defp refuse_server_owned_tags(tags) do
    owned = tags |> Object.keys() |> Enum.filter(&(&1 in @board_tags)) |> Enum.sort()

    if Object.keys(tags) != [] and ActorBox.Projects.member_of(tags) != nil do
      detail(
        422,
        "A project's conversations are started by its coordinator; leave out the 'project' tag"
      )
    else
      refuse_board_tags(owned)
    end
  end

  defp refuse_board_tags(owned) do
    if owned != [] and inbox_enabled?() do
      detail(
        422,
        "The server keeps these tags while the inbox is on; leave out " <>
          Enum.map_join(owned, ", ", &"'#{&1}'")
      )
    else
      :ok
    end
  end

  # _request_with_observability_headers: header values for the fields the
  # body did not set; header metadata under the body's.
  defp observability_headers(request, body, headers) do
    span = blank_to_nil(headers["x-openhands-observability-span-name"])
    tags = blank_to_nil(headers["x-openhands-observability-tags"])
    metadata = blank_to_nil(headers["x-openhands-observability-metadata"])
    parent = blank_to_nil(headers["x-openhands-observability-parent-span-context"])
    sent = Object.keys(body)

    updates =
      []
      |> add_if(span && "observability_span_name" not in sent, "observability_span_name", span)
      |> add_if(
        tags && "observability_tags" not in sent,
        "observability_tags",
        tags && for(t <- String.split(tags, ","), String.trim(t) != "", do: String.trim(t))
      )

    with {:ok, updates} <- header_metadata(updates, metadata, request) do
      updates =
        add_if(
          updates,
          parent && Model.get(request, "observability_parent_span_context") in [nil, ""],
          "observability_parent_span_context",
          parent
        )

      if updates == [] do
        {:ok, request}
      else
        input = Enum.reduce(updates, body, fn {k, v}, acc -> Object.put(acc, k, v) end)

        case Requests.body("StartConversationRequest", input) do
          {:ok, request} -> {:ok, request}
          {:errors, errors} -> Requests.unprocessable(errors)
          {:error, response} -> response
        end
      end
    end
  end

  defp header_metadata(updates, nil, _request), do: {:ok, updates}

  defp header_metadata(updates, metadata, request) do
    case PyJSON.decode(metadata) do
      {:ok, %Object{} = header} ->
        merged =
          Enum.reduce(Model.get(request, "observability_metadata").pairs, header, fn {k, v},
                                                                                     acc ->
            Object.put(acc, k, v)
          end)

        {:ok, updates ++ [{"observability_metadata", merged}]}

      {:ok, other} ->
        # Not a dict: the TypeAdapter's error, as the body's would read.
        {:ok, updates ++ [{"observability_metadata", other}]}

      {:error, _} ->
        detail(422, "X-OpenHands-Observability-Metadata must be a JSON object")
    end
  end

  defp add_if(updates, condition, key, value),
    do: if(condition, do: updates ++ [{key, value}], else: updates)

  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value), do: value

  defp conversation_hex(request) do
    case Model.get(request, "conversation_id") do
      nil -> ActorBox.Wire.uuid4() |> Store.hex()
      id -> id |> to_string() |> String.downcase() |> Store.hex()
    end
  end

  # _reuse_existing_conversation_locked.
  defp reuse(dir, cipher, catalog, hex, include) do
    if Store.archived?(dir, hex) do
      detail(410, @archived)
    else
      children = Map.get(API.children_index(catalog), hex, [])

      info =
        case Loaded.get(dir, hex) do
          nil -> Store.info(dir, catalog.records[hex], children, cipher)
          entry -> compose!(entry.stored, entry.state, children)
        end

      case info do
        %Model{} = info ->
          {:json, 200, render(info, include)}

        _ ->
          {:unhandled,
           "ValueError: Persisted conversation #{Store.dashed(hex)} has no base state"}
      end
    end
  end

  defp create_new(request, hex, dir, cipher, catalog, include, author, role \\ nil) do
    settings = load_settings(cipher)

    with :ok <- check_parent(request, hex, catalog),
         {:ok, sender} <- initial_sender(request, hex),
         {:ok, agent, launched, plan} <- launch(request, hex, cipher, settings, role),
         {:ok, message} <- initial_message(request, sender),
         # A first message the run cannot drive is refused before any
         # worktree is made, so a refusal leaves no checkout or branch.
         :ok <- ready_to_run(prepared(request, hex, cipher, agent, launched).state, message),
         {:ok, request} <- with_worktree(request, plan) do
      %{stored: stored, initial: initial, state: state} =
        prepared(request, hex, cipher, agent, launched)

      case persist_new(dir, hex, cipher, initial, state, stored, include) do
        :created ->
          launched_answer(request, hex, stored, state, message, sender, author, include)

        # Another server owns the id: nothing of this launch is kept.
        {:json, 409, _} = refused ->
          if plan, do: Worktree.discard(plan)
          refused

        other ->
          other
      end
    end
  end

  defp prepared(request, hex, cipher, agent, launched) do
    qualnames = Launch.tool_module_qualnames(Model.get(request, "tool_module_qualnames"), agent)
    stored = stored_conversation(request, hex, qualnames, cipher, launched)
    initial = initial_state(Model.get(request, "max_budget_per_run"), stored, agent, hex)
    state = initial |> with_policies(stored) |> with_secrets(stored)
    %{stored: stored, initial: initial, state: state}
  end

  defp launched_answer(_request, _hex, stored, state, nil, _sender, _author, include),
    do: {:json, 201, render(compose!(stored, state, []), include)}

  # _launch_prepared_conversation: the message delivered, the run started,
  # the answer composed before the run takes a step.
  defp launched_answer(request, hex, _stored, _state, message, sender, author, include) do
    with_woken(hex, fn dir, cipher, entry ->
      message_id = request |> Model.get("initial_message") |> Model.get("message_id")

      {:ok, entry} =
        Run.deliver(dir, hex, cipher, entry, message, message_id, author, sender_of(sender))

      answer = {:json, 201, render(compose!(entry.stored, entry.state, []), include)}
      Run.start(dir, hex)
      answer
    end)
  end

  # _launch_prepared_conversation's locked part. The id checked again under
  # the conversation's lock: a concurrent create of the same id may have
  # written it since the caller's check, and is reused (200) rather than
  # created twice (its first message delivered twice). The lease claimed
  # for the writes stays held while the conversation is loaded
  # (EventService.start), taken before the write's own claim ends.
  defp persist_new(dir, hex, cipher, initial, state, stored, include, before \\ fn -> :ok end) do
    conv_dir = Path.join(dir, hex)

    Run.locked(conv_dir, fn ->
      {_, _, catalog} = API.catalog()

      if Map.has_key?(catalog.records, hex) do
        reuse(dir, cipher, catalog, hex, include)
      else
        File.mkdir_p!(conv_dir)

        result =
          Lease.with_lease(conv_dir, fn ->
            with :ok <- EventLog.hold(conv_dir) do
              register_new(dir, hex, cipher, initial, state, stored, before)
            end
          end)

        case result do
          {:ok, :created} -> :created
          _ -> detail(409, "Another server owns this conversation")
        end
      end
    end)
  end

  # The new conversation written and registered under its hold; a write
  # that raises gives the hold back (as Python's failed start releases its
  # lease), so no lease outlives a conversation that never loaded.
  defp register_new(dir, hex, cipher, initial, state, stored, before) do
    conv_dir = Path.join(dir, hex)

    try do
      :ok = before.()
      write_state(conv_dir, initial, cipher)

      if Model.dump(state, :redact) |> policies() !=
           Model.dump(initial, :redact) |> policies(),
         do: write_state(conv_dir, state, cipher)

      prepare_workspace(stored)
      write_meta(conv_dir, stored, cipher)

      entry = %{
        stored: stored,
        state: state,
        signature: signature(conv_dir),
        launched: true
      }

      Loaded.put(dir, hex, entry)
      Catalog.put(dir, record(hex, stored))
      :created
    rescue
      error ->
        Loaded.drop(dir, hex)
        reraise error, __STACKTRACE__
    end
  end

  # _create_conversation_worktree: the planned worktree made, and the
  # conversation's workspace moved into it.
  defp with_worktree(request, nil), do: {:ok, request}

  defp with_worktree(request, plan) do
    with {:ok, dir} <- Worktree.create(plan) do
      {:ok, Model.put(request, "workspace", local_workspace(dir))}
    end
  end

  defp local_workspace(dir) do
    {:ok, workspace} = Model.validate("LocalWorkspace", PyJSON.object(working_dir: dir))
    workspace
  end

  # A project role's launch that fails is the caller's LaunchFailure.
  defp launch(request, hex, cipher, settings, nil),
    do: Launch.launch(request, cipher, settings, Store.dashed(hex))

  defp launch(request, hex, cipher, settings, role) do
    case Launch.launch(request, cipher, settings, Store.dashed(hex), role) do
      # A git failure is no LaunchFailure.
      {:error, {:unhandled, _}} = error -> error
      {:error, response} -> {:launch_failure, response}
      ok -> ok
    end
  end

  @doc """
  `ConversationService.start_conversation` with a `project_role`
  (`ActorBox.Conversations.Launch`): a conversation the server starts for
  a project, from a `StartConversationRequest` body, without the route's
  checks. `{:json, 201, info}`, `{:launch_failure, response}` when the
  agent cannot be launched, or another error response.
  """
  def start_in_project(%Object{} = body, role) do
    case Requests.body("StartConversationRequest", body) do
      {:ok, request} ->
        {dir, cipher, catalog} = API.catalog()
        hex = conversation_hex(request)

        case ActorBox.Conversations.RunSlots.with_slot(fn ->
               create_new(request, hex, dir, cipher, catalog, false, nil, role)
             end) do
          {:ok, response} -> response
          :full -> detail(429, ActorBox.Conversations.Run.run_limit())
        end

      {:errors, errors} ->
        Requests.unprocessable(errors)

      {:error, response} ->
        response
    end
  end

  @doc """
  `ConversationService.start_child_conversation` for a parent outside a
  project: the parent's stored configuration and agent, copied, with a
  fresh history whose first message is `task` from the parent
  (`conversation:<hex>`). The child shares the parent's workspace unless
  a worktree is asked for and could be planned, whose guidance the
  child's agent gets. The
  parent (its loaded `entry`) is read without its state lock, as the
  caller is usually the parent's own tool call. A
  `StartChildConversationResponse`, 201.
  """
  def start_child(parent_hex, parent, %Model{} = request) do
    case ActorBox.Conversations.RunSlots.with_slot(fn ->
           child_new(parent_hex, parent, request)
         end) do
      {:ok, response} -> response
      :full -> detail(429, Run.run_limit())
    end
  end

  defp child_new(parent_hex, parent, request) do
    {dir, cipher, catalog} = API.catalog()
    hex = new_child_id() |> to_string() |> String.downcase() |> Store.hex()
    workspace = Model.get(parent.stored, "workspace")
    isolation = Model.get(request, "isolation")

    planned =
      if isolation == "worktree",
        do: Worktree.plan(working_dir(parent.stored), Store.dashed(hex), nil),
        else: {:ok, nil}

    with {:ok, plan} <- planned,
         guidance = if(plan, do: [Worktree.guidance(plan)], else: []),
         agent = Launch.launch_time(Model.get(parent.state, "agent"), guidance),
         {:ok, workspace} <- child_workspace(plan, workspace),
         :ok <- if(Map.has_key?(catalog.records, hex), do: {:exists, hex}, else: :ok) do
      data =
        parent.stored
        |> Model.dump(:plaintext)
        |> Object.delete("created_at")
        |> Object.delete("updated_at")
        |> Object.put("id", hex)
        |> Object.put("workspace", Model.dump(workspace, :plaintext))
        |> Object.put("worktree", isolation == "worktree")
        |> Object.put("title", Model.get(request, "title"))
        |> Object.put("metrics", nil)
        |> Object.put("parent_conversation_id", Store.dashed(parent_hex))
        |> Object.put("forked_from_conversation_id", nil)
        |> Object.put("forked_from_event_id", nil)

      {:ok, stored} = Model.validate("StoredConversation", data)
      budget = Model.get(parent.state, "max_budget_per_run")

      initial = initial_state(budget, stored, agent, hex)
      state = initial |> with_policies(stored) |> with_secrets(stored)
      {:ok, message} = Run.message(PyJSON.object(role: "user", content: [text_part(request)]))
      sender = Sender.sender(Store.dashed(parent_hex))

      with :ok <- ready_to_run(state, message),
           :created <- persist_new(dir, hex, cipher, initial, state, stored, false) do
        with_woken(hex, fn dir, cipher, entry ->
          {:ok, entry} = Run.deliver(dir, hex, cipher, entry, message, nil, nil, sender)
          info = render(compose!(entry.stored, entry.state, []), false)
          Run.start(dir, hex)

          {:json, 201,
           PyJSON.object(
             conversation_id: Store.dashed(hex),
             parent_conversation_id: Store.dashed(parent_hex),
             status: Object.get(info, "execution_status"),
             title: Object.get(info, "title"),
             url: nil,
             workspace: to_string(Model.get(workspace, "working_dir")),
             isolation: if(plan, do: "worktree", else: "shared")
           )}
        end)
      end
    else
      {:exists, hex} ->
        {:unhandled, "ValueError: Conversation with id #{Store.dashed(hex)} already exists"}

      other ->
        other
    end
  end

  ## Forking

  @doc """
  `POST /api/conversations/{id}/fork` (`fork_conversation`): a new
  conversation with a copy of the source's events (all of them, or the
  branch up to `from_event_id`, where its HEAD then is), its agent, its
  stored configuration (a title and tags of its own) and its accumulated
  state (skills, path rules, agent state, secrets; metrics unless
  `reset_metrics`). The fork starts `idle`.
  """
  def fork(conversation_id, body, query_string) do
    query = API.query(query_string)

    with {:ok, source_hex} <- path_id(conversation_id) do
      case {API.bool_param(query, "include_skills", false),
            Requests.body(
              "ForkConversationRequest",
              if(body == nil, do: PyJSON.object([]), else: body)
            )} do
        {_, {:error, response}} ->
          response

        {{:ok, include}, {:ok, request}} ->
          with :ok <- refuse_server_owned_tags(Model.get(request, "tags")) do
            fork_from(source_hex, request, include)
          end

        {include, request} ->
          query_errors = with {:error, errors} <- include, do: errors
          body_errors = with {:errors, errors} <- request, do: errors
          Requests.unprocessable(only_errors(query_errors) ++ only_errors(body_errors))
      end
    end
  end

  defp fork_from(source_hex, request, include) do
    {_dir, _cipher, catalog} = API.catalog()
    asked = Model.get(request, "id")
    hex = (asked && Store.hex(to_string(asked))) || Store.hex(EventLog.uuid4())

    if asked != nil and Map.has_key?(catalog.records, hex) do
      taken(asked)
    else
      with_woken(
        source_hex,
        fn dir, cipher, source ->
          fork_locked(dir, cipher, source_hex, source, hex, request, include)
        end,
        detail(404, "Source conversation not found")
      )
    end
  end

  defp taken(id),
    do:
      detail(409, "Conversation with id #{Store.dashed(Store.hex(to_string(id)))} already exists")

  # Holding the source's state lock (as fork() reads it under self._state).
  defp fork_locked(dir, cipher, source_hex, source, hex, request, include) do
    source_dir = Path.join(dir, source_hex)
    from = Model.get(request, "from_event_id")
    events = EventLog.read(source_dir)
    reset = Model.get(request, "reset_metrics")

    cond do
      from != nil and not Enum.any?(events, &(Object.get(&1, "id") == from)) ->
        detail(404, "Unknown from_event_id: #{from}")

      true ->
        {copied, leaf, empty} =
          if from != nil,
            do: {EventLog.active_branch(events, from), from, false},
            else:
              {events, Model.get(source.state, "leaf_event_id"),
               Model.get(source.state, "head_is_empty")}

        tags = Model.get(request, "tags") || %Object{}

        data =
          source.stored
          |> Model.dump(:plaintext)
          |> Object.delete("created_at")
          |> Object.delete("updated_at")
          |> Object.put("id", hex)
          |> Object.put("title", Model.get(request, "title"))
          |> Object.put("tags", Model.dump(tags, :plaintext))
          |> Object.put("forked_from_conversation_id", Store.dashed(source_hex))
          |> Object.put("forked_from_event_id", from)

        data = if reset, do: Object.put(data, "metrics", nil), else: data
        {:ok, stored} = Model.validate("StoredConversation", data)

        agent = Model.get(source.state, "agent")
        budget = Model.get(source.state, "max_budget_per_run")

        state =
          initial_state(budget, stored, agent, hex)
          |> with_policies(stored)
          |> with_secrets(stored)

        state = forked_state(state, source.state, leaf, empty, reset)

        case persist_new(dir, hex, cipher, state, state, stored, include, fn ->
               EventLog.copy_into(Path.join(dir, hex), copied, events)
             end) do
          :created -> {:json, 201, render(compose!(stored, state, []), include)}
          {:json, 200, _} -> taken(Store.dashed(hex))
          other -> other
        end
    end
  end

  # What fork() carries over from the source's state.
  defp forked_state(state, source, leaf, empty, reset) do
    registry = fn s -> s |> Model.dump(:plaintext) |> Object.get("secret_registry") end
    own = Object.get(registry.(state), "secret_sources") || %Object{}
    theirs = Object.get(registry.(source), "secret_sources") || %Object{}
    sources = Enum.reduce(theirs.pairs, own, fn {k, v}, acc -> Object.put(acc, k, v) end)

    copied =
      ~w(ambient_plugin_skills ambient_plugin_mcp_servers runtime_mcp_servers activated_knowledge_skills activated_path_rules agent_state)
      |> Enum.filter(&List.keymember?(state.fields, &1, 0))
      |> Enum.map(&{&1, Model.get(source, &1)})

    copied = if reset, do: copied, else: copied ++ [{"stats", Model.get(source, "stats")}]

    plain =
      Enum.reduce(copied, Model.dump(state, :plaintext), fn {k, v}, acc ->
        Object.put(acc, k, Model.dump(v, :plaintext))
      end)
      |> Object.put("secret_registry", Object.put(registry.(state), "secret_sources", sources))
      |> Object.put("leaf_event_id", leaf)
      |> Object.put("head_is_empty", empty || false)

    {:ok, state} = Model.validate("ConversationState", plain)
    state
  end

  defp child_workspace(nil, workspace), do: {:ok, workspace}

  defp child_workspace(plan, _workspace) do
    with {:ok, dir} <- Worktree.create(plan), do: {:ok, local_workspace(dir)}
  end

  defp text_part(request), do: PyJSON.object(type: "text", text: Model.get(request, "task"))

  @doc false
  # The child's id (`conversation_service.uuid4`); tests set `:child_ids`.
  def new_child_id do
    case Application.get_env(:actor_box, :child_ids) do
      fun when is_function(fun, 0) -> fun.()
      _ -> ActorBox.Wire.uuid4()
    end
  end

  # A first message another conversation sent (`sender_conversation_id`):
  # its sender line and sender, checked as `sender_message_line` and
  # `project_sender_line` check them (422).
  defp initial_sender(request, hex) do
    with %Model{} = message <- Model.get(request, "initial_message"),
         sender_id when sender_id != nil <- Model.get(message, "sender_conversation_id") do
      tags =
        case Model.get(request, "tags") do
          %Model{} = tags -> Model.dump(tags, :plaintext)
          %Object{} = tags -> tags
          _ -> %Object{}
        end

      case Sender.line(hex, tags, sender_id) do
        {:ok, line} -> {:ok, {line, Sender.sender(sender_id)}}
        {:error, text} -> detail(422, text)
      end
    else
      _ -> {:ok, nil}
    end
  end

  defp sender_of(nil), do: nil
  defp sender_of({_line, sender}), do: sender

  # The first message, checked for what is ported; a sender's line goes
  # first.
  defp initial_message(request, sender) do
    case Model.get(request, "initial_message") do
      nil ->
        {:ok, nil}

      message ->
        dump = message |> Model.dump(:plaintext) |> Object.delete("sender_conversation_id")

        case sender do
          nil -> Run.message(dump)
          {line, _} -> Run.message(dump, line)
        end
    end
  end

  # A conversation that would run is refused before anything is written
  # when its agent cannot run here yet.
  defp ready_to_run(_state, nil), do: :ok

  defp ready_to_run(state, _message) do
    with {:ok, _} <- Run.prepare(state, true), do: :ok
  end

  defp check_parent(request, hex, catalog) do
    case Model.get(request, "parent_conversation_id") do
      nil ->
        :ok

      parent ->
        parent_hex = parent |> to_string() |> String.downcase() |> Store.hex()
        dashed = Store.dashed(parent_hex)

        cond do
          parent_hex == hex ->
            detail(422, "A conversation cannot be its own parent")

          not Map.has_key?(catalog.records, parent_hex) ->
            detail(422, "Parent conversation #{dashed} not found")

          not same_workspace?(catalog.records[parent_hex].stored, request) ->
            detail(422, "Parent conversation #{dashed} belongs to a different workspace")

          true ->
            :ok
        end
    end
  end

  defp same_workspace?(a, b), do: resolved(working_dir(a)) == resolved(working_dir(b))

  defp working_dir(model), do: model |> Model.get("workspace") |> Model.get("working_dir")

  # Path.resolve(): absolute, symlinks followed where they exist.
  defp resolved(path) do
    path = Path.expand(path)

    case :file.read_link_all(path) do
      {:ok, target} -> Path.expand(to_string(target), Path.dirname(path))
      _ -> path
    end
  end

  # The request, dumped in plaintext without the launch-only fields, as a
  # StoredConversation (its secrets decrypted when the request says they
  # are encrypted, and only those the launched profile allows).
  defp stored_conversation(request, hex, qualnames, cipher, launched) do
    data = Model.dump(request, :plaintext)
    data = Enum.reduce(@not_stored, data, &Object.delete(&2, &1))
    data = Object.put(data, "tool_module_qualnames", qualnames)
    data = Object.put(data, "secrets", scoped_secrets(Object.get(data, "secrets"), launched))
    profile = launched && Model.dump(launched, :plaintext)
    input = %Object{pairs: [{"id", hex} | data.pairs] ++ [{"launched_agent_profile", profile}]}
    context = if Model.get(request, "secrets_encrypted"), do: %{cipher: cipher}, else: %{}
    {:ok, stored} = Model.validate("StoredConversation", input, context)
    stored
  end

  defp scoped_secrets(secrets, nil), do: secrets

  defp scoped_secrets(secrets, launched) do
    case Model.get(launched, "secret_refs") do
      nil -> secrets
      allowed -> %Object{pairs: Enum.filter(secrets.pairs, fn {k, _} -> k in allowed end)}
    end
  end

  # ConversationState.create: the policies at their defaults (set after);
  # LocalConversation records no ambient plugin skills or MCP servers yet.
  defp initial_state(budget, stored, agent, hex) do
    config = Config.current()
    base = config.extra["conversations_path"] || "workspace/conversations"

    input =
      PyJSON.object(
        id: Store.dashed(hex),
        agent: Model.dump(agent, :plaintext),
        workspace: Model.dump(Model.get(stored, "workspace"), :plaintext),
        persistence_dir: Path.join(base, hex),
        max_iterations: Model.get(stored, "max_iterations"),
        max_budget_per_run: budget,
        stuck_detection: Model.get(stored, "stuck_detection"),
        tags: Model.get(stored, "tags"),
        ambient_plugin_skills: [],
        ambient_plugin_mcp_servers: []
      )

    {:ok, state} = Model.validate("ConversationState", input)
    state
  end

  defp with_policies(state, stored) do
    state
    |> Model.put("confirmation_policy", Model.get(stored, "confirmation_policy"))
    |> Model.put("security_analyzer", Model.get(stored, "security_analyzer"))
  end

  defp policies(%Object{} = dump),
    do: {Object.get(dump, "confirmation_policy"), Object.get(dump, "security_analyzer")}

  # LocalConversation's secret seeding: the agent context's secrets where
  # the registry has none (or a StaticSecret without its value), then the
  # conversation's own secrets over them. In memory only, until the next save.
  defp with_secrets(state, stored) do
    agent = Model.get(state, "agent")
    context = Model.get(agent, "agent_context")
    ctx_secrets = (match?(%Model{}, context) && Model.get(context, "secrets")) || %Object{}
    stored_secrets = Model.dump(Model.get(stored, "secrets"), :plaintext)

    if ctx_secrets.pairs == [] and stored_secrets.pairs == [] do
      state
    else
      plain = Model.dump(state, :plaintext)
      registry = Object.get(plain, "secret_registry")
      sources = Object.get(registry, "secret_sources")

      sources =
        Enum.reduce(Model.dump(ctx_secrets, :plaintext).pairs, sources, fn {name, secret}, acc ->
          existing = Object.get(acc, name)

          if existing == nil or
               (Object.get(existing, "kind") == "StaticSecret" and
                  Object.get(existing, "value") == nil),
             do: Object.put(acc, name, wrap_secret(secret)),
             else: acc
        end)

      sources =
        Enum.reduce(stored_secrets.pairs, sources, fn {name, secret}, acc ->
          Object.put(acc, name, wrap_secret(secret))
        end)

      plain =
        Object.put(plain, "secret_registry", Object.put(registry, "secret_sources", sources))

      {:ok, state} = Model.validate("ConversationState", plain)
      state
    end
  end

  defp wrap_secret(value) when is_binary(value),
    do: PyJSON.object(value: value, kind: "StaticSecret")

  defp wrap_secret(value), do: value

  defp load_settings(cipher) do
    case SettingsStore.load(SettingsStore.new(SettingsStore.default_dir(), cipher)) do
      {:ok, settings} -> settings
      _ -> nil
    end
  end

  defp inbox_enabled?, do: ActorBox.Inbox.enabled?()

  ## PATCH /api/conversations/{conversation_id}

  @doc "`update_conversation`."
  def update(conversation_id, body) do
    path = API.uuid(conversation_id, ["path", "conversation_id"])
    request = Requests.body("UpdateConversationRequest", body)

    case {path, request} do
      {_, {:error, response}} ->
        response

      {{:ok, hex}, {:ok, request}} ->
        do_update(hex, request, Object.has_key?(body, "max_budget_per_run"))

      {path, request} ->
        path_errors = with {:error, errors} <- path, do: errors
        body_errors = with {:errors, errors} <- request, do: errors
        Requests.unprocessable(only_errors(path_errors) ++ only_errors(body_errors))
    end
  end

  defp do_update(hex, request, budget_sent) do
    with_woken(hex, fn dir, cipher, entry ->
      current = Model.get(entry.stored, "tags") || %Object{}
      requested = Model.get(request, "tags")

      if requested != nil and ActorBox.Projects.member_of(current) == nil and
           ActorBox.Projects.member_of(requested) != nil do
        detail(
          422,
          "A conversation joins a project only when the project's coordinator starts it"
        )
      else
        save_update(
          dir,
          cipher,
          entry,
          hex,
          request,
          client_tags(current, requested),
          budget_sent
        )
      end
    end)
  end

  defp save_update(dir, cipher, entry, hex, request, tags, budget_sent) do
    conv_dir = Path.join(dir, hex)
    title = Model.get(request, "title")

    stored =
      entry.stored
      |> Model.put("updated_at", utc_now())
      |> then(&if(title, do: Model.put(&1, "title", String.trim(title)), else: &1))
      |> then(&if(tags, do: Model.put(&1, "tags", tags), else: &1))

    write_meta(conv_dir, stored, cipher)
    entry = %{entry | stored: stored}
    entry = if tags, do: set_field(conv_dir, entry, "tags", tags, cipher), else: entry

    entry =
      if budget_sent,
        do:
          set_field(
            conv_dir,
            entry,
            "max_budget_per_run",
            Model.get(request, "max_budget_per_run"),
            cipher
          ),
        else: entry

    Loaded.put(dir, hex, entry)
    Catalog.put(dir, record(hex, stored))
    {:json, 200, PyJSON.object(success: true)}
  end

  defp client_tags(_current, nil), do: nil

  # _client_tags: the keys the server owns on this conversation keep their
  # current values (Python walks a frozenset there: the order of more than
  # one kept key is hash-seeded; actor-box keeps a fixed one).
  defp client_tags(current, requested) do
    case ActorBox.Projects.server_owned(current) do
      [] ->
        requested

      owned ->
        kept = Enum.reject(requested.pairs, fn {k, _} -> k in owned end)

        owned =
          for key <- owned, Object.has_key?(current, key), do: {key, Object.get(current, key)}

        %Object{pairs: kept ++ owned}
    end
  end

  @doc """
  The server's own change to a conversation's tags (`set_conversation_tag`,
  `AttentionService.set_resolved`): `fun` gets the current tags and returns
  `{:write, tags, result}` to save them (meta.json with a new `updated_at`,
  then the state and its `tags` update event, as `update_conversation`
  saves a tag change) or `{:keep, result}`. Under the state lock, which
  also serializes it with every other tag change. Returns `{:ok, result}`,
  `:not_found`, or the response a conversation that cannot be woken gives
  (archived: 410).
  """
  def change_tags(hex, fun) do
    with_woken(
      hex,
      fn dir, cipher, entry ->
        current = Model.get(entry.stored, "tags") || %Object{}

        case fun.(current) do
          {:keep, result} ->
            {:changed, result}

          {:write, tags, result} ->
            conv_dir = Path.join(dir, hex)

            stored =
              entry.stored |> Model.put("updated_at", utc_now()) |> Model.put("tags", tags)

            write_meta(conv_dir, stored, cipher)
            entry = set_field(conv_dir, %{entry | stored: stored}, "tags", tags, cipher)
            Loaded.put(dir, hex, entry)
            Catalog.put(dir, record(hex, stored))
            {:changed, result}
        end
      end,
      :not_found
    )
    |> case do
      {:changed, result} -> {:ok, result}
      other -> other
    end
  end

  ## DELETE /api/conversations/{conversation_id}

  @doc "`delete_conversation`."
  def delete(conversation_id) do
    with {:ok, hex} <- path_id(conversation_id) do
      {dir, cipher, catalog} = API.catalog()
      record = catalog.records[hex]
      conv_dir = Path.join(dir, hex)

      if Loaded.get(dir, hex) == nil and inactive_history?(dir, cipher, catalog, hex, record) do
        if remove_history(conv_dir) do
          Catalog.remove(dir, hex)
          Subscribers.close(conv_dir, 4004, "Conversation deleted")
          {:json, 200, PyJSON.object(success: true)}
        else
          not_found()
        end
      else
        with_woken(hex, fn dir, _cipher, entry ->
          Run.stop(conv_dir)
          ActorBox.Tools.Terminal.close(conv_dir)
          ActorBox.MCP.Sessions.close(Path.basename(conv_dir))
          ActorBox.Secrets.Registry.forget(Path.expand(conv_dir))
          File.rm_rf(conv_dir)
          Loaded.drop(dir, hex)
          Catalog.remove(dir, hex)
          Subscribers.close(conv_dir, 4004, "Conversation deleted")
          # Standalone deletion: the disk cleanup is best effort.
          remove_unused_worktree(dir, hex, entry.stored)
          {:json, 200, PyJSON.object(success: true)}
        end)
      end
    end
  end

  @doc """
  `delete_conversation(id, project_id=...)`: delete a member of project
  `project_hex`, moving its history into `pending` (the project's
  `.project-deletions` folder) for the caller to remove. Returns whether
  it was deleted: false when it is not that project's member, is busy or
  is owned by another server; `:worktree_failed` when its worktree could
  not be removed.
  """
  def delete_member(hex, project_hex, pending) do
    {dir, cipher, catalog} = API.catalog()
    record = catalog.records[hex]
    conv_dir = Path.join(dir, hex)
    tags = if record, do: Model.get(record.stored, "tags") || %Object{}, else: %Object{}

    cond do
      record == nil or Object.get(tags, "project") != project_hex ->
        false

      Loaded.get(dir, hex) == nil and inactive_history?(dir, cipher, catalog, hex, record) ->
        cond do
          not remove_unused_worktree(dir, hex, record.stored) ->
            :worktree_failed

          move_history(conv_dir, pending) ->
            Catalog.remove(dir, hex)
            Subscribers.close(conv_dir, 4004, "Conversation deleted")
            true

          true ->
            false
        end

      true ->
        result =
          with_woken(hex, fn dir, _cipher, entry ->
            Run.stop(conv_dir)
            ActorBox.Tools.Terminal.close(conv_dir)
            ActorBox.MCP.Sessions.close(Path.basename(conv_dir))
            ActorBox.Secrets.Registry.forget(Path.expand(conv_dir))
            Loaded.drop(dir, hex)
            Subscribers.close(conv_dir, 4004, "Conversation deleted")

            cond do
              not remove_unused_worktree(dir, hex, entry.stored) -> :worktree_failed
              move_history(conv_dir, pending) -> :deleted
              true -> :kept
            end
          end)

        case result do
          :deleted ->
            Catalog.remove(dir, hex)
            true

          :worktree_failed ->
            :worktree_failed

          _ ->
            false
        end
    end
  end

  # _remove_history with a project: under the lease, renamed into the
  # project's pending folder.
  defp move_history(conv_dir, pending) do
    if not File.dir?(conv_dir) or symlink?(conv_dir) do
      false
    else
      case Lease.with_lease(conv_dir, fn ->
             File.mkdir_p!(pending)
             File.rename!(conv_dir, Path.join(pending, Path.basename(conv_dir)))
           end) do
        {:ok, {:ok, _}} -> true
        {:ok, :ok} -> true
        _ -> false
      end
    end
  end

  # A conversation that is not loaded and is broken or archived is removed
  # without waking it.
  defp inactive_history?(dir, cipher, catalog, hex, record) do
    broken =
      if record,
        do: match?({:broken, _}, API.catalog_item(dir, cipher, record, %{})),
        else: Enum.any?(catalog.broken, &(&1.id == hex))

    broken or (record != nil and Store.archived?(dir, hex))
  end

  # _remove_history: under the lease, unless another server owns it.
  defp remove_history(conv_dir) do
    cond do
      not File.dir?(conv_dir) or symlink?(conv_dir) ->
        false

      true ->
        case Lease.with_lease(conv_dir, fn -> File.rm_rf(conv_dir) end) do
          {:ok, {:ok, _}} -> true
          _ -> false
        end
    end
  end

  defp symlink?(path), do: match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path))

  ## POST /api/conversations/{conversation_id}/archive

  @doc "`archive_conversation`."
  def archive(conversation_id) do
    with {:ok, hex} <- path_id(conversation_id) do
      {dir, cipher, catalog} = API.catalog()
      conv_dir = Path.join(dir, hex)

      case catalog.records[hex] do
        nil ->
          not_found()

        record ->
          if Store.archived?(dir, hex) do
            # Archiving again retries a removal that failed.
            archived(dir, hex, record.stored)
          else
            entry = Loaded.get(dir, hex)

            result =
              Run.locked(conv_dir, fn ->
                Lease.with_lease(conv_dir, fn ->
                  archive_locked(dir, hex, conv_dir, entry, record, cipher)
                end)
              end)

            case result do
              {:ok, stored} ->
                Catalog.put(dir, record(hex, stored))
                Subscribers.close(conv_dir, 4010, "Conversation archived")
                archived(dir, hex, stored)

              :held ->
                detail(409, "Another server owns this conversation")
            end
          end
      end
    end
  end

  defp archived(dir, hex, stored) do
    if remove_unused_worktree(dir, hex, stored),
      do: {:json, 200, PyJSON.object(success: true)},
      else: worktree_failed()
  end

  defp worktree_failed,
    do: {:server_error, 500, "Failed to remove the conversation's worktree"}

  # _remove_unused_worktree: the folder holding the conversation's
  # worktree removed, unless another conversation that is not archived
  # works in it. False when the removal failed.
  defp remove_unused_worktree(dir, hex, stored) do
    case Worktree.dir_of(working_dir(stored)) do
      nil ->
        true

      worktree ->
        {_, _, catalog} = API.catalog()

        used =
          Enum.any?(catalog.records, fn {other, record} ->
            other != hex and Worktree.dir_of(working_dir(record.stored)) == worktree and
              not Store.archived?(dir, other)
          end)

        used or Worktree.remove(worktree)
    end
  end

  defp archive_locked(dir, hex, conv_dir, entry, record, cipher) do
    entry = if entry, do: Loaded.get(dir, hex) || entry

    stored =
      if entry do
        Run.stop(conv_dir)
        ActorBox.Tools.Terminal.close(conv_dir)
        ActorBox.MCP.Sessions.close(Path.basename(conv_dir))
        ActorBox.Secrets.Registry.forget(Path.expand(conv_dir))
        entry = Run.pause_entry(dir, hex, cipher, entry)
        # EventService.pause publishes the state afterwards.
        Subscribers.publish(conv_dir, nil, Events.full_state(entry.state))
        # EventService.save_meta: the metadata as it is, updated_at moved
        # on only by activity (the pause's own event).
        stored =
          EventLog.with_activity(conv_dir, refreshed_metadata(dir, hex, entry.stored, cipher))

        write_meta(conv_dir, stored, cipher)
        Loaded.drop(dir, hex)
        stored
      else
        record.stored
      end

    archived_at =
      PyDatetime.from_ns(System.os_time(:nanosecond))
      |> String.replace_suffix("Z", "+00:00")

    FileLock.atomic_write(
      Path.join(conv_dir, "archived.json"),
      PyJSON.encode_spaced!(PyJSON.object(archived_at: archived_at))
    )

    stored
  end

  @doc """
  `schedule_auto_title`'s save: `title` and a new `updated_at` in
  `meta.json`, unless the conversation has a title by now or is not
  loaded (deleted, archived).
  """
  def save_title(dir, hex, title) do
    conv_dir = Path.join(dir, hex)

    Run.locked(conv_dir, fn ->
      with %{stored: stored} = entry <- Loaded.get(dir, hex),
           nil <- Model.get(stored, "title") do
        stored = stored |> Model.put("title", title) |> Model.put("updated_at", utc_now())
        write_meta(conv_dir, stored, Store.cipher())
        Loaded.put(dir, hex, %{entry | stored: stored})
        Catalog.put(dir, record(hex, stored))
      end

      :ok
    end)
  end

  ## GET /api/conversations/{conversation_id}/agent_final_response

  @doc "`get_conversation_agent_final_response`; a reader does not wake a conversation."
  def final_response(conversation_id, principal) do
    with {:ok, hex} <- path_id(conversation_id) do
      {dir, _cipher, catalog} = API.catalog()
      reader = principal != nil and principal.role == :read

      case {reader, Loaded.get(dir, hex), Map.has_key?(catalog.records, hex)} do
        {true, %{} = entry, _} ->
          answer(Path.join(dir, hex), entry.state)

        {true, nil, true} ->
          if Store.archived?(dir, hex),
            do: archived_answer(dir, hex),
            else: detail(409, @not_running)

        {true, nil, false} ->
          not_found()

        {false, _, _} ->
          if Map.has_key?(catalog.records, hex) and Store.archived?(dir, hex),
            do: archived_answer(dir, hex),
            else:
              with_woken(hex, fn dir, _cipher, entry ->
                answer(Path.join(dir, hex), entry.state)
              end)
      end
    end
  end

  @doc """
  `get_event_service(id, wake=principal.role is WRITE)`, then
  `fun.(entry)`: a reader does not wake a conversation (not loaded: 409,
  archived 410; unknown: `not_found`); a writer wakes it.
  """
  def with_service(hex, principal, fun, not_found \\ not_found()) do
    {dir, _cipher, catalog} = API.catalog()

    if principal != nil and principal.role == :read do
      case {Loaded.get(dir, hex), Map.has_key?(catalog.records, hex)} do
        {%{} = entry, _} ->
          fun.(entry)

        {nil, true} ->
          if Store.archived?(dir, hex),
            do: detail(410, @archived),
            else: detail(409, @not_running)

        {nil, false} ->
          not_found
      end
    else
      with_woken(hex, fn _dir, _cipher, entry -> fun.(entry) end, not_found)
    end
  end

  defp answer(conv_dir, %Model{} = state) do
    answer_from(conv_dir, Model.get(state, "leaf_event_id"), Model.get(state, "head_is_empty"))
  end

  defp archived_answer(dir, hex) do
    conv_dir = Path.join(dir, hex)

    with {:ok, raw} <- File.read(Path.join(conv_dir, "base_state.json")),
         {:ok, %Object{} = state} <- PyJSON.decode(raw) do
      answer_from(
        conv_dir,
        Object.get(state, "leaf_event_id"),
        Object.get(state, "head_is_empty") == true
      )
    else
      _ -> not_found()
    end
  end

  defp answer_from(conv_dir, leaf_event_id, head_is_empty) do
    events = EventLog.read(conv_dir)
    leaf = EventLog.active_leaf(events, leaf_event_id, head_is_empty)
    text = events |> EventLog.active_branch(leaf) |> EventLog.final_response()
    {:json, 200, PyJSON.object(response: text)}
  end

  ## Waking a conversation

  @doc "`ConversationArchived`: the 410 of a write to an archived conversation."
  def archived_response, do: detail(410, @archived)

  @doc """
  `_get_or_load_event_service`: unknown is 404 (`not_found`, Python's
  bare `Not Found` by default), archived 410, a folder another server owns
  404; else `fun.(dir, cipher, entry)` under the lease, the conversation
  loaded (`ActorBox.Conversations.Loaded`).
  """
  def with_woken(hex, fun, not_found \\ not_found()) do
    {dir, cipher, catalog} = API.catalog()
    conv_dir = Path.join(dir, hex)

    case catalog.records[hex] do
      nil ->
        not_found

      record ->
        if Store.archived?(dir, hex) do
          detail(410, @archived)
        else
          result =
            Run.locked(conv_dir, fn ->
              Lease.with_lease(conv_dir, fn ->
                case wake(dir, hex, record, cipher) do
                  {:ok, entry} -> fun.(dir, cipher, entry)
                  {:error, response} -> response
                end
              end)
            end)

          case result do
            {:ok, response} -> response
            :held -> not_found
          end
        end
    end
  end

  defp wake(dir, hex, record, cipher) do
    case Loaded.get(dir, hex) do
      nil ->
        conv_dir = Path.join(dir, hex)

        with {:ok, raw} <- File.read(Path.join(conv_dir, "base_state.json")),
             {:ok, data} <- PyJSON.decode(raw),
             {:ok, state} <- Model.validate("ConversationState", data, %{cipher: cipher}) do
          stored = fresh_stored(dir, hex, record, cipher)
          ActorBox.Conversations.ClientTools.restore(Model.get(stored, "client_tools"))
          prepare_workspace(stored)
          # EventService.start: the stored policy and analyzer set again,
          # over whatever the API set since (saved if they differ).
          woken = with_policies(state, stored)

          if Model.dump(woken, :redact) |> policies() != Model.dump(state, :redact) |> policies(),
            do: write_state(conv_dir, woken, cipher)

          state = with_secrets(woken, stored)
          entry = %{stored: stored, state: state, signature: signature(conv_dir)}
          entry = Loaded.put(dir, hex, recover_running(conv_dir, entry, cipher))

          # _reconcile_stale_goal_status: no goal loop survives a reload.
          case ActorBox.Conversations.Goal.stale_update(conv_dir) do
            nil -> {:ok, entry}
            event -> {:ok, Run.append_event(dir, hex, entry, event, cipher)}
          end
        else
          {:error, :enoent} ->
            {:error,
             {:unhandled,
              "ValueError: Cannot start a new conversation without an agent: no base_state.json to resume and no agent was provided."}}

          other ->
            {:error,
             {:unhandled, "Cannot resume conversation #{Store.dashed(hex)}: #{inspect(other)}"}}
        end

      entry ->
        # A rename elsewhere leaves base_state.json as it was, so a loaded
        # entry reads meta.json again too, under the same lease.
        # Access counts as activity: the idle timer starts again.
        entry = %{entry | stored: refreshed_metadata(dir, hex, entry.stored, cipher)}
        {:ok, Loaded.put(dir, hex, entry)}
    end
  end

  # EventService._recover_stale_running_status: a state loaded as running
  # was left by a crash or a shutdown mid-run (no run of this server is
  # going, and no other server holds the lease): it becomes error. A run
  # with tool calls would also get errors for its unanswered calls; this
  # port does not run tools yet.
  defp recover_running(conv_dir, entry, cipher) do
    if Model.get(entry.state, "execution_status") == "running" and not Run.running?(conv_dir),
      do: set_field(conv_dir, entry, "execution_status", "error", cipher),
      else: entry
  end

  @doc """
  `ConversationService.__aenter__`'s crash recovery: every conversation
  stored as `running` is loaded (and so marked `error`, see `with_woken/3`).
  """
  def recover_running_conversations do
    {dir, _cipher, catalog} = API.catalog()

    for {hex, _record} <- catalog.records,
        Store.read_status(Path.join([dir, hex, "base_state.json"])) == "running" do
      try do
        with_woken(hex, fn _dir, _cipher, _entry -> :ok end)
      rescue
        error ->
          Logger.error(
            "error_recovering_running_conversation:#{Store.dashed(hex)}: #{Exception.message(error)}"
          )
      end
    end

    :ok
  end

  # Loading reads meta.json again: another server may have renamed or
  # retagged the conversation since the catalog was read, and a later
  # write of meta.json must not put the old values back.
  defp fresh_stored(dir, hex, record, cipher) do
    case Store.read_stored(dir, hex, cipher) do
      {:ok, stored} ->
        Catalog.update(dir, hex, &%{&1 | stored: stored, cache: nil})
        stored

      :error ->
        record.stored
    end
  end

  # A loaded entry keeps its in-memory stored conversation (secret values
  # a redacted meta.json no longer has), with the metadata another server
  # can change by PATCH, title and tags, taken from meta.json.
  defp refreshed_metadata(dir, hex, stored, cipher) do
    case Store.read_stored(dir, hex, cipher) do
      {:ok, on_disk} ->
        stored =
          Enum.reduce(~w(title tags), stored, fn field, acc ->
            Model.put(acc, field, Model.get(on_disk, field))
          end)

        Catalog.update(dir, hex, &%{&1 | stored: stored, cache: nil})
        stored

      :error ->
        stored
    end
  end

  # EventService._prepare_workspace_dir: the working directory made, and a
  # git repository unless it already is one (git failing is only logged).
  defp prepare_workspace(stored) do
    dir = working_dir(stored)
    File.mkdir_p(dir)

    try do
      case System.cmd("git", ["rev-parse", "--git-dir"], cd: dir, stderr_to_stdout: true) do
        {_, 0} -> :ok
        _ -> System.cmd("git", ["init"], cd: dir, stderr_to_stdout: true)
      end
    rescue
      error ->
        Logger.warning(
          "Failed to initialize git repository at #{dir}: #{Exception.message(error)}"
        )
    end

    :ok
  end

  ## The state and its files

  # ConversationState.__setattr__: a changed field saves the state and logs
  # a ConversationStateUpdateEvent.
  @doc false
  def set_field(conv_dir, entry, field, value, cipher, opts \\ []) do
    if not Keyword.get(opts, :force, false) and
         py_equal(
           Model.dump(Model.get(entry.state, field), :plaintext),
           Model.dump(value, :plaintext)
         ) do
      Map.put(entry, :last_update, nil)
    else
      state = Model.put(entry.state, field, value)
      write_state(conv_dir, state, cipher)

      written =
        EventLog.append(
          conv_dir,
          EventLog.state_update(field, update_value(value)),
          Model.get(state, "leaf_event_id"),
          Model.get(state, "head_is_empty")
        )

      %{entry | state: state, signature: signature(conv_dir)}
      |> Map.put(:last_update, {field, Object.get(written, "id")})
    end
  end

  # The event's `value`: a model stays one inside the event, so the event's
  # own dump (`exclude_none`) reaches into it; `ConversationStats` is dumped
  # by the event's validator first (Nones kept).
  # A None value: the update carries no `value` (exclude_none).
  defp update_value(nil), do: nil

  defp update_value(%Model{name: name} = value) when name != "ConversationStats",
    do: Model.dump(value, :redact, exclude_none: true)

  defp update_value(value), do: Model.dump(value, :redact)

  # Python's `==` on dumped values: dicts compare by key and value, in any
  # order (reordered tags are no change).
  @doc false
  def py_equal(a, b), do: unordered(a) == unordered(b)

  defp unordered(%PyJSON.Object{pairs: pairs}),
    do: {:dict, Map.new(pairs, fn {k, v} -> {k, unordered(v)} end)}

  defp unordered(list) when is_list(list), do: Enum.map(list, &unordered/1)
  defp unordered(other), do: other

  defp mode(nil), do: :redact
  defp mode(cipher), do: {:encrypted, cipher}

  @doc false
  def write_state(conv_dir, state, cipher) do
    text = state |> Model.dump(mode(cipher), exclude_none: true) |> PyJSON.encode_pydantic!()
    :ok = FileLock.atomic_write(Path.join(conv_dir, "base_state.json"), text)
  end

  # StoredConversation's `id` and `forked_from_conversation_id` are
  # `OpenHandsUUID`s, written in JSON as 32 hex digits; the generated schema
  # only says "uuid", which the model engine writes dashed.
  @doc """
  A closing conversation's unsaved activity time: `meta.json` as it is on
  disk, with `updated_at` moved on to it if that is later.
  """
  def save_activity(dir, hex, activity) do
    cipher = Store.cipher()
    conv_dir = Path.join(dir, hex)

    with {:ok, disk} <- Store.read_stored(dir, hex, cipher),
         newer when newer != disk <- EventLog.at_activity(disk, activity) do
      write_meta(conv_dir, newer, cipher)

      # The catalog reads it as written.
      Catalog.update(
        dir,
        hex,
        &%{&1 | stored: EventLog.at_activity(&1.stored, activity), cache: nil}
      )
    end

    :ok
  end

  @doc """
  EventService.update_secrets: a launched agent profile's `secret_refs`
  (when a list) gains the names it lacks, and meta.json is saved.
  """
  def add_secret_refs(conv_dir, entry, names, cipher) do
    with %Model{} = profile <- Model.get(entry.stored, "launched_agent_profile"),
         refs when is_list(refs) <- Model.get(profile, "secret_refs"),
         new when new != refs <- Enum.uniq(refs ++ names),
         true <- names != [] do
      stored =
        Model.put(entry.stored, "launched_agent_profile", Model.put(profile, "secret_refs", new))

      write_meta(conv_dir, stored, cipher)
      %{entry | stored: stored}
    else
      _ -> entry
    end
  end

  defp write_meta(conv_dir, stored, cipher) do
    data = Model.dump(stored, mode(cipher))

    data =
      Enum.reduce(["id", "forked_from_conversation_id"], data, fn key, acc ->
        case Object.get(acc, key) do
          id when is_binary(id) -> Object.put(acc, key, Store.hex(id))
          _ -> acc
        end
      end)

    text = PyJSON.encode_pydantic!(data)
    :ok = FileLock.atomic_write(Path.join(conv_dir, "meta.json"), text)
    EventLog.activity_saved(conv_dir)
  end

  @doc false
  def signature(conv_dir), do: Store.state_signature(Path.join(conv_dir, "base_state.json"))

  defp record(hex, stored),
    do: %{id: hex, stored: stored, status: "idle", signature: nil, cache: nil}

  defp utc_now, do: PyDatetime.from_ns(System.os_time(:nanosecond))

  ## Answers

  defp compose!(stored, state, children) do
    {:ok, info} = Store.compose(stored, state, children)
    info
  end

  # The create route's answer: no runtime_info, skills trimmed unless asked.
  defp render(info, include) do
    info = if include, do: info, else: Store.trim_skills(info)
    Model.dump(info, :redact, by_alias: true)
  end

  defp path_id(conversation_id) do
    case API.uuid(conversation_id, ["path", "conversation_id"]) do
      {:ok, hex} -> {:ok, hex}
      {:error, errors} -> Requests.unprocessable(errors)
    end
  end

  defp not_found, do: detail(404, "Not Found")

  defp detail(status, message), do: {:json, status, PyJSON.object(detail: message)}
end
