defmodule ActorBox.Profiles.AgentAPI do
  @moduledoc """
  The Python server's `agent_profiles_router.py`: named agent launch specs
  under `/api/agent-profiles` (list, read, save, rename, activate, delete,
  materialize), with the same statuses, bodies and errors, and the lazy
  seed of the `default` profile. Handlers answer as `ActorBox.Settings.API`'s
  do.

  The active pointer (`active_agent_profile_id` in `settings.json`) is
  kept on a stored profile: a writer's list, and the delete of the active
  profile, move a missing or dangling pointer to `default`, seeding it
  from the current agent settings when absent (and mirroring a really
  configured live LLM into a `default` LLM profile), or else to the first
  other profile with an id.

  `materialize` checks the body, the stored profile and the settings file
  as Python does, then would preview the launch (resolve the LLM, MCP and
  meta-profile references, build the agent with its skills and tools):
  that part needs the launch pipeline and answers 501 here.
  """

  require Logger

  alias ActorBox.{Cipher, Config, PyErrors, PyJSON, Requests}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Profiles.{AgentStore, LLMStore}
  alias ActorBox.Settings.{Model, Store, Validators}

  @pattern "^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"
  @max_profiles 50
  @max_llm_profiles 50
  @unreadable "Settings file is corrupted or encrypted with a different key"

  defp cipher, do: Cipher.from_config(Config.current())
  defp profile_dir, do: Store.default_dir()
  defp agents, do: AgentStore.dir(profile_dir())
  defp settings_store, do: Store.new(profile_dir(), cipher())

  ## GET /api/agent-profiles

  @doc "`list_agent_profiles`: a writer repairs the pointer first; a reader changes nothing."
  def list(principal) do
    dir = agents()

    with {:ok, settings} <- load_settings(),
         {:ok, settings} <- if(principal.role == :read, do: {:ok, settings}, else: ensure(dir)),
         {:ok, infos} <- infos(AgentStore.summaries(dir)) do
      {:json, 200,
       PyJSON.object(
         profiles: infos,
         active_agent_profile_id: Model.get(settings, "active_agent_profile_id")
       )}
    end
  end

  # After the repair, the settings as stored (or the defaults).
  defp ensure(dir) do
    with :ok <- ensure_active_profile(dir), do: load_settings()
  end

  # AgentProfileInfo(**summary) for each, in order; the first that fails
  # is pydantic's ValidationError, which the server does not catch (a 500).
  defp infos(summaries) do
    Enum.reduce_while(summaries, {:ok, []}, fn summary, {:ok, acc} ->
      case Model.validate("AgentProfileInfo", summary) do
        {:ok, info} ->
          {:cont, {:ok, [Model.dump(info, :plaintext) | acc]}}

        {:error, {:validation, errors}} ->
          {:halt, {:error, {:unhandled, PyErrors.validation_error("AgentProfileInfo", errors)}}}
      end
    end)
    |> case do
      {:ok, infos} -> {:ok, Enum.reverse(infos)}
      error -> error
    end
  end

  # settings_store.load_existing() or PersistedSettings().
  @doc false
  def load_settings do
    store = settings_store()

    case Store.load_existing(store) do
      {:ok, nil} -> {:ok, elem(Model.default(), 1)}
      {:ok, settings} -> {:ok, settings}
      {:error, {:unreadable, _}} -> {:error, {:json, 409, %{detail: @unreadable}}}
      {:error, reason} -> {:error, {:unhandled, os_error(reason, Store.path(store))}}
    end
  end

  ## The active pointer

  @doc """
  `_ensure_active_profile`: under the store's lock, a pointer that names no
  stored profile moves to `default` (seeded when absent and the store has
  room), else to the first other profile with an id.
  """
  def ensure_active_profile(dir) do
    AgentStore.locked(dir, fn ->
      with {:ok, settings} <- load_settings() do
        active = Model.get(settings, "active_agent_profile_id")

        if active != nil and AgentStore.name_for_id(dir, active) != nil do
          :ok
        else
          case profile_to_activate(dir, settings) do
            nil ->
              :ok

            {:error, _} = error ->
              error

            {name, id} ->
              case Store.update(settings_store(), &Model.put(&1, "active_agent_profile_id", id)) do
                {:ok, _} ->
                  Logger.info("Activated agent profile '#{name}' (id=#{id})")
                  :ok

                {:error, {:refused, message}} ->
                  {:error, {:unhandled, "RuntimeError: " <> message}}

                {:error, reason} ->
                  {:error, {:unhandled, inspect(reason)}}
              end
          end
        end
      end
    end)
  end

  defp profile_to_activate(dir, settings) do
    seeded =
      case AgentStore.load(dir, AgentStore.seed_name()) do
        {:ok, profile} ->
          {Model.get(profile, "name"), Model.get(profile, "id")}

        {:error, :not_found} ->
          case seed_default_profile(dir, settings) do
            {:ok, profile} -> {Model.get(profile, "name"), Model.get(profile, "id")}
            {:error, :limit} -> nil
            {:error, _} = error -> error
          end

        {:error, _} ->
          Logger.warning(
            "Agent profile '#{AgentStore.seed_name()}' exists but failed to load; leaving it as-is"
          )

          nil
      end

    seeded ||
      Enum.find_value(AgentStore.summaries(dir), fn s ->
        id = Object.get(s, "id")

        if Validators.truthy?(id) and Object.get(s, "name") != AgentStore.seed_name(),
          do: {Object.get(s, "name"), AgentStore.py_str(id)}
      end)
  end

  # _seed_default_profile.
  defp seed_default_profile(dir, settings) do
    agent = Model.get(settings, "agent_settings")
    active_llm = Model.get(settings, "active_profile")

    active_llm =
      if not Validators.truthy?(active_llm) and Model.get(agent, "agent_kind") != "acp",
        do: seed_default_llm_profile(Model.get(agent, "llm")),
        else: active_llm

    with {:ok, profile} <- build_seed_profile(agent, active_llm),
         :ok <- AgentStore.save(dir, profile, @max_profiles) do
      Logger.info(
        "Seeded default agent profile '#{Model.get(profile, "name")}' (id=#{Model.get(profile, "id")})"
      )

      {:ok, profile}
    end
  end

  # _seed_default_llm_profile: mirror a really configured live LLM into a
  # `default` LLM profile, never over one that exists (even unreadable).
  defp seed_default_llm_profile(llm) do
    name = AgentStore.seed_name()
    store = LLMStore.new(profile_dir())

    case LLMStore.load(store, name, cipher()) do
      {:error, :not_found} ->
        if real_config?(llm) do
          case LLMStore.save(store, name, llm,
                 include_secrets: true,
                 cipher: cipher(),
                 max_profiles: @max_llm_profiles,
                 explicit_null_effort: persisted_effort?()
               ) do
            :ok ->
              Logger.info("Seeded default LLM profile '#{name}'")

            {:error, :limit} ->
              Logger.warning(
                "Could not seed default LLM profile '#{name}': profile limit reached"
              )

            other ->
              Logger.warning("Could not seed default LLM profile '#{name}': #{inspect(other)}")
          end
        end

        name

      _ ->
        name
    end
  end

  # Whether the live LLM has `reasoning_effort` among its set fields, as
  # pydantic counts them: the persisted settings name it (a stored null
  # stays null in the profile; an omitted one would load as the default).
  defp persisted_effort? do
    with {:ok, bytes} <- File.read(Store.path(settings_store())),
         {:ok, %Object{} = data} <- PyJSON.decode(bytes),
         %Object{} = agent <- Object.get(data, "agent_settings"),
         %Object{} = llm <- Object.get(agent, "llm") do
      Object.has_key?(llm, "reasoning_effort")
    else
      _ -> false
    end
  end

  # _llm_has_real_config.
  defp real_config?(llm) do
    key = Model.get(llm, "api_key")
    base_url = Model.get(llm, "base_url")

    (is_binary(key) and not Validators.blank?(key)) or
      Map.get(llm.computed, "is_subscription", false) == true or
      Model.get(llm, "auth_type") == "subscription" or
      (is_binary(base_url) and not Validators.blank?(base_url))
  end

  @doc """
  `build_seed_profile(agent_settings, active_llm_profile)`: the behaviour
  of the live agent settings as a `default` profile.
  """
  def build_seed_profile(agent, active_llm) do
    payload =
      if Model.get(agent, "agent_kind") == "acp" do
        command = Model.get(agent, "acp_command")
        args = Model.get(agent, "acp_args")

        PyJSON.object(
          agent_kind: "acp",
          name: AgentStore.seed_name(),
          acp_server: Model.get(agent, "acp_server"),
          acp_model: Model.get(agent, "acp_model"),
          acp_effort: Model.get(agent, "acp_effort"),
          acp_session_mode: Model.get(agent, "acp_session_mode"),
          acp_prompt_timeout: Model.get(agent, "acp_prompt_timeout"),
          acp_startup_timeout: Model.get(agent, "acp_startup_timeout"),
          acp_command: if(Validators.truthy?(command), do: shlex_join(command)),
          acp_args: if(Validators.truthy?(args), do: args),
          mcp_server_refs: nil
        )
      else
        context = Model.get(agent, "agent_context")
        verification = Model.get(agent, "verification")
        tools = Model.get(agent, "tools")

        PyJSON.object(
          name: AgentStore.seed_name(),
          llm_profile_ref:
            if(Validators.truthy?(active_llm), do: active_llm, else: AgentStore.seed_name()),
          agent: Model.get(agent, "agent"),
          tools: if(tools, do: Model.dump(tools, :plaintext)),
          disabled_skills: Model.get(context, "disabled_skills"),
          persona: Model.get(agent, "persona"),
          system_message_suffix: Model.get(context, "system_message_suffix"),
          condenser: Model.dump(Model.get(agent, "condenser"), :plaintext),
          verification:
            PyJSON.object(
              for field <-
                    ~w(critic_enabled critic_mode enable_iterative_refinement critic_threshold max_refinement_iterations critic_server_url critic_model_name),
                  do: {field, Model.get(verification, field)}
            ),
          enable_classify_and_switch_llm_tool:
            Model.get(agent, "enable_classify_and_switch_llm_tool"),
          meta_profile_ref: Model.get(agent, "active_meta_profile"),
          tool_concurrency_limit: Model.get(agent, "tool_concurrency_limit"),
          mcp_server_refs: nil
        )
      end

    case AgentStore.validate(payload) do
      {:ok, profile} -> {:ok, profile}
      {:error, reason} -> {:error, {:unhandled, AgentStore.error_text(reason)}}
    end
  end

  # shlex.join.
  defp shlex_join(args), do: Enum.map_join(args, " ", &shlex_quote/1)

  defp shlex_quote(""), do: "''"

  defp shlex_quote(arg) do
    if arg =~ ~r/\A[A-Za-z0-9_@%+=:,.\/-]+\z/,
      do: arg,
      else: "'" <> String.replace(arg, "'", "'\"'\"'") <> "'"
  end

  ## GET /api/agent-profiles/{name}

  @doc "`get_agent_profile`."
  def get(name) do
    with :ok <- check_name(name),
         {:ok, profile} <- load(name) do
      {:json, 200, PyJSON.object(name: name, profile: AgentStore.dump(profile))}
    end
  end

  defp load(name) do
    case AgentStore.load(agents(), name) do
      {:ok, profile} -> {:ok, profile}
      {:error, :not_found} -> {:error, not_found(name)}
      {:error, {:invalid, message}} -> {:error, {:json, 400, %{detail: message}}}
    end
  end

  defp not_found(name), do: {:json, 404, %{detail: "Agent profile '#{name}' not found"}}

  ## POST /api/agent-profiles/{name}

  @doc "`save_agent_profile` (201): the path name wins; the id is the server's."
  def save(name, body) do
    with {:ok, body} <- dict_body(name, body),
         {:ok, profile} <- validate_payload(Object.put(body, "name", name)) do
      case AgentStore.save_preserving_identity(agents(), profile, @max_profiles) do
        {:ok, _} ->
          Logger.info("Saved agent profile '#{name}'")
          {:json, 201, PyJSON.object(name: name, message: "Agent profile '#{name}' saved")}

        {:error, :limit} ->
          {:json, 409,
           %{
             detail:
               "Agent profile limit reached (#{@max_profiles}). Delete a profile before saving a new one."
           }}

        {:error, reason} ->
          {:unhandled, inspect(reason)}
      end
    end
  end

  # `body: dict[str, Any]` with the path parameter, in one 422.
  defp dict_body(name, body) do
    path_errors = name_errors(name)

    body_errors =
      case body do
        %Object{} ->
          []

        nil ->
          [PyJSON.object(type: "missing", loc: ["body"], msg: "Field required", input: nil)]

        {:bytes, _} ->
          :bytes

        other ->
          [
            PyJSON.object(
              type: "dict_type",
              loc: ["body"],
              msg: "Input should be a valid dictionary",
              input: other
            )
          ]
      end

    cond do
      body_errors == :bytes -> {:error, elem(Requests.body("AgentProfileInfo", body), 1)}
      path_errors ++ body_errors == [] -> {:ok, body}
      true -> {:error, Requests.unprocessable(path_errors ++ body_errors)}
    end
  end

  # _validate_profile_payload: pydantic's errors as loc/type/msg (422), any
  # other failure "Invalid agent profile".
  defp validate_payload(payload) do
    case AgentStore.validate(payload) do
      {:ok, profile} ->
        {:ok, profile}

      {:error, {:validation, errors}} ->
        {:error,
         {:json, 422,
          PyJSON.object(
            detail:
              Enum.map(errors, fn e ->
                PyJSON.object(loc: e.loc, type: e.type, msg: e.msg)
              end)
          )}}

      {:error, _} ->
        {:error, {:json, 422, %{detail: "Invalid agent profile"}}}
    end
  end

  ## DELETE /api/agent-profiles/{name}

  @doc """
  `delete_agent_profile` (idempotent): deleting the active profile clears
  the pointer, resets ACP agent settings to OpenHands, and repairs the
  pointer.
  """
  def delete(name) do
    dir = agents()

    with :ok <- check_name(name) do
      deleted_id = summary_id(dir, name)

      with :ok <- if(deleted_id, do: settings_readable(), else: :ok),
           :ok <- os(AgentStore.delete(dir, name)),
           :ok <- if(deleted_id, do: clear_pointer(dir, name, deleted_id), else: :ok) do
        Logger.info("Deleted agent profile '#{name}'")
        {:json, 200, PyJSON.object(name: name, message: "Agent profile '#{name}' deleted")}
      end
    end
  end

  # _summary_id_for_name.
  defp summary_id(dir, name) do
    name = AgentStore.canonical(name)

    Enum.find_value(AgentStore.summaries(dir), fn s ->
      if Object.get(s, "name") == name do
        case Object.get(s, "id") do
          nil -> false
          id -> AgentStore.py_str(id) || inspect(id)
        end
      end
    end) || nil
  end

  defp settings_readable do
    with {:ok, _} <- load_settings(), do: :ok
  end

  defp os(:ok), do: :ok
  defp os({:error, reason}), do: {:error, {:unhandled, inspect(reason)}}

  defp clear_pointer(dir, name, deleted_id) do
    with {:ok, settings} <- load_settings() do
      if Model.get(settings, "active_agent_profile_id") == deleted_id do
        result =
          Store.update(settings_store(), fn s ->
            if Model.get(s, "active_agent_profile_id") != deleted_id do
              s
            else
              Process.put({__MODULE__, :cleared}, true)
              s = Model.put(s, "active_agent_profile_id", nil)
              agent = Model.get(s, "agent_settings")
              kind = Model.get(agent, "agent_kind")

              if kind != "openhands" do
                {:ok, reset} =
                  ActorBox.Settings.API.apply_agent_diff(
                    s,
                    PyJSON.object(agent_kind: "openhands")
                  )

                Logger.info(
                  "Reset agent_settings to default (agent_settings was agent_kind='#{kind}')"
                )

                Model.put(s, "agent_settings", reset)
              else
                s
              end
            end
          end)

        cleared = Process.delete({__MODULE__, :cleared}) || false

        case result do
          {:ok, _} when cleared ->
            Logger.info("Cleared active pointer for deleted profile '#{name}'")
            ensure_active_profile(dir)

          {:ok, _} ->
            :ok

          {:error, {:refused, message}} ->
            {:error, {:unhandled, "RuntimeError: " <> message}}

          {:error, reason} ->
            {:error, {:unhandled, inspect(reason)}}
        end
      else
        :ok
      end
    end
  end

  ## POST /api/agent-profiles/{name}/rename

  @doc "`rename_agent_profile`: the id stays, so the pointer follows."
  def rename(name, body) do
    with {:ok, request} <- request(name, "RenameAgentProfileRequest", body) do
      new_name = Model.get(request, "new_name")

      case AgentStore.rename(agents(), name, new_name) do
        :ok ->
          message =
            if name == new_name,
              do: "Agent profile '#{name}' unchanged (same name)",
              else: "Agent profile '#{name}' renamed to '#{new_name}'"

          Logger.info(message)
          {:json, 200, PyJSON.object(name: new_name, message: message)}

        {:error, :not_found} ->
          not_found(name)

        {:error, :exists} ->
          {:json, 409, %{detail: "Agent profile '#{new_name}' already exists"}}

        {:error, {:invalid, message}} ->
          {:json, 400, %{detail: message}}

        {:error, reason} ->
          {:unhandled, inspect(reason)}
      end
    end
  end

  ## POST /api/agent-profiles/{profile_id}/activate

  @doc "`activate_agent_profile`: the pointer only, by the stable id."
  def activate(profile_id) do
    with :ok <-
           check(Requests.path_string("profile_id", profile_id, 128, "^[\\s\\S]*$")) do
      known =
        for s <- AgentStore.summaries(agents()),
            id = Object.get(s, "id"),
            id != nil,
            do: AgentStore.py_str(id)

      if profile_id in known do
        case Store.update(settings_store(), &Model.put(&1, "active_agent_profile_id", profile_id)) do
          {:ok, _} ->
            Logger.info("Activated agent profile id '#{profile_id}'")

            {:json, 200,
             PyJSON.object(
               id: profile_id,
               message: "Agent profile '#{profile_id}' activated",
               agent_settings_applied: false
             )}

          {:error, reason} ->
            Logger.error("Failed to activate agent profile: #{inspect(reason)}")
            {:server_error, 500, "Failed to activate agent profile"}
        end
      else
        {:json, 404, %{detail: "Agent profile with id '#{profile_id}' not found"}}
      end
    end
  end

  ## POST /api/agent-profiles/{name}/materialize

  @doc """
  `materialize_agent_profile`, up to the launch preview: the body, the
  draft or stored profile, and the settings file are checked as Python
  does; the preview itself answers 501.
  """
  def materialize(name, body) do
    with {:ok, draft} <- materialize_body(name, body),
         {:ok, _profile} <-
           if(draft,
             do: validate_payload(Object.put(draft, "name", name)),
             else: load(name)
           ),
         {:ok, _settings} <- load_settings() do
      {:json, 501,
       %{
         detail:
           "Not implemented in actor-box yet: previewing an agent profile's launch (resolving its LLM, MCP and meta-profile references and building the agent with its skills and tools)"
       }}
    end
  end

  # MaterializeAgentProfileRequest | None (extra="forbid"; `profile` a raw
  # dict or null), with the path parameter, in one 422.
  defp materialize_body(name, body) do
    path_errors = name_errors(name)

    {draft, body_errors} =
      case body do
        nil ->
          {nil, []}

        %Object{pairs: pairs} ->
          {draft, errors} =
            case Object.fetch(body, "profile") do
              {:ok, %Object{} = profile} ->
                {profile, []}

              {:ok, nil} ->
                {nil, []}

              {:ok, other} ->
                {nil,
                 [
                   PyJSON.object(
                     type: "value_error",
                     loc: ["body", "profile"],
                     msg: "Value error, profile must be an object",
                     input: other,
                     ctx: PyJSON.object(error: "profile must be an object")
                   )
                 ]}

              :error ->
                {nil, []}
            end

          extra =
            for {key, value} <- pairs, key != "profile" do
              PyJSON.object(
                type: "extra_forbidden",
                loc: ["body", key],
                msg: "Extra inputs are not permitted",
                input: value
              )
            end

          {draft, errors ++ extra}

        other ->
          case Requests.body("MaterializeAgentProfileRequest", other) do
            {:errors, errors} -> {nil, errors}
            {:error, response} -> throw({:respond, response})
          end
      end

    if path_errors ++ body_errors == [],
      do: {:ok, draft},
      else: {:error, Requests.unprocessable(path_errors ++ body_errors)}
  catch
    {:respond, response} -> {:error, response}
  end

  ## Helpers

  defp name_errors(name), do: Requests.path_string("name", name, 64, @pattern)

  defp check_name(name), do: check(name_errors(name))

  defp check([]), do: :ok
  defp check(errors), do: {:error, Requests.unprocessable(errors)}

  defp request(name, model, body) do
    path_errors = name_errors(name)

    case Requests.body(model, body) do
      {:ok, request} when path_errors == [] -> {:ok, request}
      {:ok, _} -> {:error, Requests.unprocessable(path_errors)}
      {:errors, errors} -> {:error, Requests.unprocessable(path_errors ++ errors)}
      {:error, response} -> {:error, response}
    end
  end

  defp os_error(reason, path), do: "#{:file.format_error(reason)}: '#{path}'"
end
