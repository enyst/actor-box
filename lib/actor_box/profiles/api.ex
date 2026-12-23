defmodule ActorBox.Profiles.API do
  @moduledoc """
  The Python server's `profiles_router.py`: named LLM configurations under
  `/api/profiles` (list, read, save, validate, rename, activate, delete),
  with the same statuses, bodies and errors. Handlers answer as
  `ActorBox.Settings.API`'s do.

  `validate` checks the body, the profile name, a linked provider
  connection and a subscription login as Python does, then would send a
  one-token completion to the provider: that part needs a live provider and
  answers 501 here.
  """

  require Logger

  alias ActorBox.{Cipher, Config, PyJSON, Requests}
  alias ActorBox.LLM.{ConnectionsAPI, ProviderConnections, Subscription}
  alias ActorBox.Profiles.{AgentRefs, LLMStore}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.{Model, Store}

  @pattern "^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"
  @max_profiles 50
  @unreadable "Settings file is corrupted or encrypted with a different key: restore that key as OH_SECRET_KEY or add it to OH_PREVIOUS_SECRET_KEYS"

  defp cipher, do: Cipher.from_config(Config.current())
  defp store, do: LLMStore.new(Store.default_dir())
  defp settings_store, do: Store.new(Store.default_dir(), cipher())

  @doc "The 422 errors of the `{name}` path parameter (`ProfileName`)."
  def name_errors(name), do: Requests.path_string("name", name, 64, @pattern)

  ## GET /api/profiles

  @doc "`list_profiles`."
  def list do
    with {:ok, settings} <- load_settings(),
         {:ok, summaries} <- store() |> LLMStore.list_summaries() |> ConnectionsAPI.domain(),
         {:ok, infos} <- profile_infos(summaries) do
      {:json, 200,
       PyJSON.object(profiles: infos, active_profile: Model.get(settings, "active_profile"))}
    end
  end

  # settings_store.load() or PersistedSettings().
  defp load_settings do
    case Store.load(settings_store()) do
      {:ok, nil} -> {:ok, elem(Model.default(), 1)}
      {:ok, settings} -> {:ok, settings}
      {:error, reason} -> {:error, {:unhandled, os_error(reason, Store.path(settings_store()))}}
    end
  end

  # ProfileInfo(**summary): model, base_url and provider_connection_id must
  # be strings or null, else pydantic's ValidationError escapes (a 500).
  defp profile_infos(summaries) do
    Enum.reduce_while(summaries, {:ok, []}, fn s, {:ok, acc} ->
      errors =
        for field <- [:model, :base_url, :provider_connection_id],
            value = Map.fetch!(s, field),
            not (is_binary(value) or value == nil),
            do: %{
              type: "string_type",
              loc: [Atom.to_string(field)],
              msg: "Input should be a valid string",
              input: value
            }

      if errors == [] do
        info =
          PyJSON.object(
            name: s.name,
            model: s.model,
            base_url: s.base_url,
            provider_connection_id: s.provider_connection_id,
            provider_connection_broken: s.provider_connection_broken,
            api_key_set: s.api_key_set
          )

        {:cont, {:ok, [info | acc]}}
      else
        {:halt, {:error, {:unhandled, ActorBox.PyErrors.validation_error("ProfileInfo", errors)}}}
      end
    end)
    |> case do
      {:ok, infos} -> {:ok, Enum.reverse(infos)}
      error -> error
    end
  end

  ## GET /api/profiles/{name}

  @doc "`get_profile`. `expose` is the first `X-Expose-Secrets` value, if any."
  def get(name, principal, expose) do
    store = store()

    with :ok <- check_name(name),
         {:ok, mode} <- ActorBox.Settings.API.parse_expose(expose),
         {:ok, llm} <-
           store
           |> LLMStore.load(name, cipher(), resolve_provider: mode == "plaintext")
           |> load_error(name),
         {:ok, config} <- dump_config(llm, mode),
         {:ok, key_set} <- api_key_set(store, llm) do
      config =
        if principal.role == :read, do: Object.delete(config, "extra_headers"), else: config

      {:json, 200, PyJSON.object(name: name, config: config, api_key_set: key_set)}
    end
  end

  defp dump_config(llm, nil), do: {:ok, llm |> Model.dump(:redact) |> Object.put("api_key", nil)}
  defp dump_config(llm, "plaintext"), do: {:ok, Model.dump(llm, :plaintext)}

  defp dump_config(llm, "encrypted") do
    {:ok, Model.dump(llm, {:encrypted, cipher()})}
  rescue
    Model.MissingCipherError ->
      {:error,
       {:server_error, 503,
        "Encryption not available: OH_SECRET_KEY is not configured. Cannot return encrypted secrets."}}
  end

  # _profile_api_key_set: the profile's own key, or its connection's.
  defp api_key_set(store, llm) do
    key = Model.get(llm, "api_key")
    id = Model.get(llm, "provider_connection_id")

    cond do
      is_binary(key) and not ActorBox.Settings.Validators.blank?(key) ->
        {:ok, true}

      not ActorBox.Settings.Validators.truthy?(id) ->
        {:ok, false}

      true ->
        with {:ok, connection} <-
               store.connections
               |> ProviderConnections.get(id, cipher())
               |> ConnectionsAPI.domain() do
          {:ok, connection != nil and ProviderConnections.api_key_value(connection) != nil}
        end
    end
  end

  ## POST /api/profiles/{name}

  @doc "`save_profile` (201)."
  def save(name, body) do
    store = store()

    with {:ok, request} <- request(name, "SaveProfileRequest", body) do
      llm = LLMStore.decrypt_incoming(Model.get(request, "llm"), cipher())

      explicit_null_effort =
        match?(%Object{}, Object.get(body, "llm")) and
          Object.has_key?(Object.get(body, "llm"), "reasoning_effort")

      store
      |> LLMStore.save(name, llm,
        include_secrets: Model.get(request, "include_secrets"),
        cipher: cipher(),
        max_profiles: @max_profiles,
        explicit_null_effort: explicit_null_effort
      )
      |> case do
        :ok ->
          Logger.info("Saved profile '#{name}'")
          {:json, 201, PyJSON.object(name: name, message: "Profile '#{name}' saved")}

        {:error, :limit} ->
          {:json, 409,
           %{
             detail:
               "Profile limit reached (#{@max_profiles}). Delete a profile before saving a new one."
           }}

        {:error, :decryption} ->
          key_mismatch(name)

        {:error, {:os, reason}} ->
          {:unhandled, inspect(reason)}

        error ->
          error |> ConnectionsAPI.domain() |> elem(1)
      end
    end
  end

  ## POST /api/profiles/{name}/validate

  @doc "`validate_profile`, up to the provider call."
  def validate(name, body) do
    store = store()

    with {:ok, request} <- request(name, "ValidateProfileRequest", body),
         llm = LLMStore.decrypt_incoming(Model.get(request, "llm"), cipher()),
         {:ok, llm} <- store |> LLMStore.resolve(llm, cipher()) |> load_error(name) do
      if Model.get(llm, "auth_type") == "subscription" do
        case Subscription.runtime_llm(llm) do
          {:error, {:value_error, message}} ->
            {:json, 200,
             PyJSON.object(
               valid: false,
               error: PyJSON.object(type: "ValueError", message: message)
             )}

          {:error, {:deferred, what}} ->
            deferred("validating #{what}")
        end
      else
        deferred("validating an LLM config against its provider (needs a live provider)")
      end
    end
  end

  ## DELETE /api/profiles/{name}

  @doc "`delete_profile`: idempotent, refused while an agent profile cites it."
  def delete(name) do
    profile_dir = Store.default_dir()
    store = store()
    agents = AgentRefs.dir(profile_dir)

    with :ok <- check_name(name), do: delete(store, agents, name)
  end

  defp delete(store, agents, name) do
    result =
      AgentRefs.locked(agents, fn ->
        case AgentRefs.referrers(agents, name) do
          [] ->
            LLMStore.delete(store, name)

          referrers ->
            {:error,
             {:json, 409,
              %{
                detail:
                  "LLM profile is referenced by #{length(referrers)} agent profile(s): #{Enum.join(referrers, ", ")}"
              }}}
        end
      end)

    with :ok <- profile_result(result),
         :ok <- set_active_if_matches(name, nil) do
      Logger.info("Deleted profile '#{name}'")
      {:json, 200, PyJSON.object(name: name, message: "Profile '#{name}' deleted")}
    end
  end

  ## POST /api/profiles/{name}/rename

  @doc "`rename_profile`: the active pointer and agent-profile citations follow."
  def rename(name, body) do
    profile_dir = Store.default_dir()
    store = store()
    agents = AgentRefs.dir(profile_dir)

    with {:ok, request} <- request(name, "RenameProfileRequest", body) do
      new_name = Model.get(request, "new_name")

      result =
        AgentRefs.locked(agents, fn ->
          case LLMStore.rename(store, name, new_name) do
            :ok ->
              AgentRefs.rewrite(agents, name, LLMStore.canonical(new_name))

            {:error, :not_found} ->
              {:error, {:json, 404, %{detail: "Profile '#{name}' not found"}}}

            {:error, :exists} ->
              {:error, {:json, 409, %{detail: "Profile '#{new_name}' already exists"}}}

            error ->
              error
          end
        end)

      with :ok <- profile_result(result),
           :ok <- if(name != new_name, do: set_active_if_matches(name, new_name), else: :ok) do
        message =
          if name == new_name,
            do: "Profile '#{name}' unchanged (same name)",
            else: "Profile '#{name}' renamed to '#{new_name}'"

        Logger.info(message)
        {:json, 200, PyJSON.object(name: new_name, message: message)}
      end
    end
  end

  defp profile_result(:ok), do: :ok
  defp profile_result({:error, {:json, _, _}} = error), do: error
  defp profile_result({:error, {:os, reason}}), do: {:error, {:unhandled, inspect(reason)}}
  defp profile_result({:error, {:unhandled, _}} = error), do: error
  defp profile_result(error), do: ConnectionsAPI.domain(error)

  # _set_active_profile_if_matches: compared as store keys.
  defp set_active_if_matches(old_name, new_name) do
    with {:ok, settings} <- load_settings() do
      active = Model.get(settings, "active_profile")

      if active != nil and LLMStore.canonical(active) == LLMStore.canonical(old_name) do
        value = if new_name, do: LLMStore.canonical(new_name)

        case Store.update(settings_store(), &Model.put(&1, "active_profile", value)) do
          {:ok, _} -> :ok
          {:error, {:refused, _}} -> {:error, {:unhandled, "Settings file is unreadable"}}
          {:error, reason} -> {:error, {:unhandled, inspect(reason)}}
        end
      else
        :ok
      end
    end
  end

  ## POST /api/profiles/{name}/activate

  @doc "`activate_profile`: the profile's LLM into the settings, and the pointer."
  def activate(name) do
    store = store()

    with :ok <- check_name(name),
         {:ok, llm} <- store |> LLMStore.load(name, cipher(), strict: true) |> load_error(name) do
      result =
        Store.update(settings_store(), fn settings ->
          agent = Model.get(settings, "agent_settings")
          applied? = openhands?(agent)

          settings =
            if applied?,
              do: Model.put(settings, "agent_settings", Model.put(agent, "llm", llm)),
              else: settings

          Process.put({__MODULE__, :applied}, applied?)
          Model.put(settings, "active_profile", LLMStore.canonical(name))
        end)

      applied? = Process.delete({__MODULE__, :applied})

      case result do
        {:ok, _} ->
          Logger.info("Activated profile '#{name}'")

          {:json, 200,
           PyJSON.object(
             name: name,
             message:
               if(applied?,
                 do: "Profile '#{name}' activated and applied to current settings",
                 else: "Profile '#{name}' activated"
               ),
             llm_applied: applied?
           )}

        {:error, {:refused, message}} ->
          Logger.error("Failed to activate profile: #{message}")
          {:json, 409, %{detail: @unreadable}}

        {:error, _posix} ->
          Logger.error("Failed to activate profile - file I/O error")
          {:server_error, 500, "Failed to activate profile"}
      end
    end
  end

  @doc "Whether agent settings carry an LLM (`isinstance(..., OpenHandsAgentSettings)`)."
  def openhands?(agent), do: agent.name in ["OpenHandsAgentSettings", "LLMAgentSettings"]

  @doc false
  # A profile load's errors as the routes answer them.
  def load_error({:ok, _} = ok, _name), do: ok

  def load_error({:error, :not_found}, name),
    do: {:error, {:json, 404, %{detail: "Profile '#{name}' not found"}}}

  def load_error({:error, :decryption}, name), do: {:error, key_mismatch(name)}

  def load_error({:error, {:provider_missing, message}}, _name),
    do: {:error, {:json, 422, %{detail: message}}}

  def load_error({:error, {:deferred, what}}, _name), do: {:error, deferred("loading #{what}")}
  def load_error(error, _name), do: ConnectionsAPI.domain(error)

  defp key_mismatch(name) do
    Logger.error("Refusing to use profile '#{name}': its key cannot be decrypted")

    {:json, 409,
     %{
       detail:
         "Profile '#{name}' is encrypted with a different key: restore that key as OH_SECRET_KEY or add it to OH_PREVIOUS_SECRET_KEYS"
     }}
  end

  defp check_name(name) do
    case name_errors(name) do
      [] -> :ok
      errors -> {:error, Requests.unprocessable(errors)}
    end
  end

  # The path name's errors, then the body's, in one 422.
  defp request(name, model, body) do
    path_errors = name_errors(name)

    case Requests.body(model, body) do
      {:ok, request} when path_errors == [] -> {:ok, request}
      {:ok, _} -> {:error, Requests.unprocessable(path_errors)}
      {:errors, errors} -> {:error, Requests.unprocessable(path_errors ++ errors)}
      {:error, response} -> {:error, response}
    end
  end

  defp deferred(what), do: {:json, 501, %{detail: "Not implemented in actor-box yet: #{what}"}}

  defp os_error(reason, path), do: "#{:file.format_error(reason)}: '#{path}'"
end
