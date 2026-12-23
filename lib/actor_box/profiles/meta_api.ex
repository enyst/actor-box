defmodule ActorBox.Profiles.MetaAPI do
  @moduledoc """
  The Python server's `meta_profiles_router.py`: model-routing
  configurations under `/api/meta-profiles` (list, read, save, delete,
  activate), with the same statuses, bodies and errors. Activating one
  records `active_meta_profile` and wires the routing tool into OpenHands
  agent settings (`PersistedSettings.update`); agent settings that cannot
  route (ACP) record nothing (`applied: false`).
  """

  require Logger

  alias ActorBox.{Cipher, Config, PyErrors, PyJSON, Requests}
  alias ActorBox.Profiles.{AgentAPI, MetaStore}
  alias ActorBox.Settings.{Model, Store}

  @pattern "^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"
  @max 50
  @unreadable "Settings file is corrupted or encrypted with a different key"

  defp cipher, do: Cipher.from_config(Config.current())
  defp profile_dir, do: Store.default_dir()
  defp settings_store, do: Store.new(profile_dir(), cipher())
  defp context, do: if(cipher(), do: %{cipher: cipher()}, else: %{})

  ## GET /api/meta-profiles

  @doc "`list_meta_profiles`."
  def list do
    with {:ok, settings} <- AgentAPI.load_settings(),
         {:ok, infos} <- infos(MetaStore.summaries(profile_dir())) do
      {:json, 200,
       PyJSON.object(
         meta_profiles: infos,
         active_meta_profile: Model.get(settings, "active_meta_profile")
       )}
    end
  end

  # MetaProfileInfo(**summary); the first that fails is a 500.
  defp infos(summaries) do
    Enum.reduce_while(summaries, {:ok, []}, fn summary, {:ok, acc} ->
      case Model.validate("MetaProfileInfo", summary) do
        {:ok, info} ->
          {:cont, {:ok, [Model.dump(info, :plaintext) | acc]}}

        {:error, {:validation, errors}} ->
          {:halt, {:error, {:unhandled, PyErrors.validation_error("MetaProfileInfo", errors)}}}
      end
    end)
    |> case do
      {:ok, infos} -> {:ok, Enum.reverse(infos)}
      error -> error
    end
  end

  ## GET /api/meta-profiles/{name}

  @doc "`get_meta_profile`."
  def get(name) do
    with :ok <- check(name_errors(name)),
         {:ok, meta} <- load(name) do
      {:json, 200, PyJSON.object(name: name, config: Model.dump(meta, :plaintext))}
    end
  end

  defp load(name) do
    case MetaStore.load(profile_dir(), name) do
      {:ok, meta} ->
        {:ok, meta}

      {:error, :not_found} ->
        {:error, {:json, 404, %{detail: "Meta-profile '#{name}' not found"}}}

      {:error, {:invalid, message}} ->
        {:error, {:json, 400, %{detail: message}}}
    end
  end

  ## POST /api/meta-profiles/{name}

  @doc "`save_meta_profile` (201): a meta-profile must route somewhere."
  def save(name, body) do
    path_errors = name_errors(name)

    body_result =
      case Requests.body("MetaProfile", body) do
        {:ok, meta} ->
          if Model.get(meta, "classes") == [] and Model.get(meta, "prompt_template") == nil,
            do:
              {:errors,
               [
                 Requests.render_error(%{
                   type: "value_error",
                   loc: [],
                   msg:
                     "Value error, A meta-profile needs either classes or a prompt_template to route.",
                   input: body
                 })
               ]},
            else: {:ok, meta}

        other ->
          other
      end

    case body_result do
      {:ok, meta} when path_errors == [] ->
        case MetaStore.save(profile_dir(), name, meta, @max) do
          :ok ->
            Logger.info("Saved meta-profile '#{name}'")
            {:json, 201, PyJSON.object(name: name, message: "Meta-profile '#{name}' saved")}

          {:error, :limit} ->
            {:json, 409,
             %{
               detail:
                 "Meta-profile limit reached (#{@max}). Delete a meta-profile before saving a new one."
             }}

          {:error, reason} ->
            {:unhandled, inspect(reason)}
        end

      {:ok, _} ->
        Requests.unprocessable(path_errors)

      {:errors, errors} ->
        Requests.unprocessable(path_errors ++ errors)

      {:error, response} ->
        response
    end
  end

  ## DELETE /api/meta-profiles/{name}

  @doc "`delete_meta_profile` (idempotent): clears the pointer when it names this one."
  def delete(name) do
    with :ok <- check(name_errors(name)) do
      existed = name in MetaStore.names(MetaStore.dir(profile_dir()))

      with {:ok, _} <- if(existed, do: AgentAPI.load_settings(), else: {:ok, nil}),
           :ok <- os(MetaStore.delete(profile_dir(), name)),
           :ok <- if(existed, do: clear_if_active(name), else: :ok) do
        Logger.info("Deleted meta-profile '#{name}'")
        {:json, 200, PyJSON.object(name: name, message: "Meta-profile '#{name}' deleted")}
      end
    end
  end

  defp os(:ok), do: :ok
  defp os({:error, reason}), do: {:error, {:unhandled, inspect(reason)}}

  # _set_active_meta_profile_if_matches(old_name, None).
  defp clear_if_active(name) do
    with {:ok, settings} <- AgentAPI.load_settings() do
      if Model.get(settings, "active_meta_profile") == name do
        update =
          Store.update(settings_store(), fn s ->
            if Model.get(s, "active_meta_profile") != name do
              s
            else
              payload = %{
                "active_meta_profile" => nil,
                "agent_settings_diff" => PyJSON.object(meta_profile: nil)
              }

              case ActorBox.Settings.API.apply_payload(s, payload, context()) do
                {:ok, updated} -> updated
                :invalid -> throw({:meta, :invalid})
              end
            end
          end)

        case update do
          {:ok, _} ->
            Logger.info("Cleared active_meta_profile for deleted meta-profile '#{name}'")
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
  catch
    {:meta, :invalid} -> {:error, {:unhandled, "ValueError: Settings validation failed"}}
  end

  ## POST /api/meta-profiles/{name}/activate

  @doc "`activate_meta_profile`."
  def activate(name) do
    with :ok <- check(name_errors(name)),
         {:ok, meta} <- load(name) do
      payload = %{
        "active_meta_profile" => name,
        "agent_settings_diff" => PyJSON.object(meta_profile: Model.dump(meta, :plaintext))
      }

      result =
        try do
          Store.update(settings_store(), fn s ->
            case ActorBox.Settings.API.apply_payload(s, payload, context()) do
              {:ok, updated} -> updated
              :invalid -> throw({:meta, :invalid})
            end
          end)
        catch
          {:meta, :invalid} -> {:error, :invalid}
        end

      case result do
        {:ok, settings} ->
          if Model.get(settings, "active_meta_profile") == name do
            Logger.info("Activated meta-profile '#{name}'")

            {:json, 200,
             PyJSON.object(name: name, message: "Meta-profile '#{name}' activated", applied: true)}
          else
            Logger.info("Meta-profile '#{name}' not activated: agent cannot route")

            {:json, 200,
             PyJSON.object(
               name: name,
               message:
                 "Meta-profile '#{name}' not activated: the current agent settings cannot route between models",
               applied: false
             )}
          end

        {:error, {:refused, message}} ->
          Logger.error("Failed to activate meta-profile: #{message}")
          {:json, 409, %{detail: @unreadable}}

        {:error, :invalid} ->
          {:unhandled, "ValueError: Settings validation failed"}

        {:error, _posix} ->
          Logger.error("Failed to activate meta-profile - file I/O error")
          {:server_error, 500, "Failed to activate meta-profile"}
      end
    end
  end

  ## Helpers

  defp name_errors(name), do: Requests.path_string("name", name, 64, @pattern)

  defp check([]), do: :ok
  defp check(errors), do: {:error, Requests.unprocessable(errors)}
end
