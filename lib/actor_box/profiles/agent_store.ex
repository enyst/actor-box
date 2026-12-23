defmodule ActorBox.Profiles.AgentStore do
  @moduledoc """
  The SDK's `AgentProfileStore` (`openhands/sdk/profiles/agent_profile_store.py`)
  and the `AgentProfile` union (`agent_profile.py`), as the agent server
  builds them: one JSON file per named, secret-free launch spec in
  `<profile dir>/agent-profiles/<name>.json`.

  - Names match `^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$`; `x.json` addresses
    profile `x`. The stored `name` always equals the file stem.
  - A profile is `OpenHandsAgentProfile` (`agent_kind: "openhands"`, the
    default) or `ACPAgentProfile` (`"acp"`), validated by
    `ActorBox.Settings.Model` after the schema migrations (v1 to v4), and
    written as `json.dumps(model_dump(mode="json"), indent=2)` through a
    0600 temporary file.
  - Summaries are read from the raw JSON: files with an invalid name,
    unreadable or corrupt JSON, or a non-object top level are skipped.
  - Every operation holds the store's lock (`.agent-profiles.lock`).

  Errors: `:not_found`, `{:invalid, message}` (Python's `Invalid`, a 400),
  `:limit`, `:exists`.
  """

  alias ActorBox.{FileLock, PyErrors, PyJSON}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Profiles.AgentRefs
  alias ActorBox.Settings.{Migrations, Model, Validators}

  @name ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/
  @kinds ~w(OpenHandsAgentProfile ACPAgentProfile)
  @union_title "tagged-union[function-after[_normalize_available_llm_profile_refs(), OpenHandsAgentProfile],ACPAgentProfile]"
  @seed_name "default"

  @doc "The name of the seeded default profile (`SEED_PROFILE_NAME`)."
  def seed_name, do: @seed_name

  @doc "The store's directory under the profile directory (created, as the constructor does)."
  def dir(profile_dir), do: AgentRefs.dir(profile_dir)

  @doc """
  Run `fun` holding the store's lock. Re-entrant within a process, as
  `filelock.FileLock` is within a thread.
  """
  def locked(dir, fun) do
    key = {__MODULE__, :locked, dir}

    if Process.get(key) do
      fun.()
    else
      AgentRefs.locked(dir, fn ->
        Process.put(key, true)

        try do
          fun.()
        after
          Process.delete(key)
        end
      end)
    end
  end

  @doc "`canonical_profile_name`."
  def canonical(name), do: String.replace_suffix(name, ".json", "")

  defp path(dir, name) do
    clean = canonical(name)

    if Regex.match?(@name, clean),
      do: {:ok, Path.join(dir, clean <> ".json")},
      else:
        {:error,
         {:invalid,
          "Invalid profile name: #{Validators.py_repr(name)}. Profile names must be 1-64 characters, start with a letter or digit, and contain only letters, digits, '.', '_', or '-'."}}
  end

  defp json_files(dir) do
    case File.ls(dir) do
      {:ok, files} -> files |> Enum.filter(&String.ends_with?(&1, ".json")) |> Enum.sort()
      _ -> []
    end
  end

  ## Validation (agent_profile.py)

  @doc """
  `validate_agent_profile(data)`: the persisted migrations, then the
  discriminated union. `{:ok, model}`, `{:error, {:validation, errors}}`
  or `{:error, {:exception, type, message}}` (a `TypeError` or
  `ValueError` raised outside pydantic).
  """
  def validate(%Object{} = data) do
    case migrate(data) do
      {:ok, payload} -> Model.validate_union(@kinds, payload)
      error -> error
    end
  catch
    {:nested, errors} -> {:error, {:validation, errors}}
  end

  def validate(_data),
    do:
      {:error, {:exception, "TypeError", "AgentProfile payload must be a mapping or BaseModel."}}

  @doc "`str(e)` of a failed `validate/1`, as the store's load reports it."
  def error_text({:validation, errors}), do: PyErrors.validation_error(@union_title, errors)
  def error_text({:exception, _type, message}), do: message

  @version 4

  # _apply_persisted_migrations.
  defp migrate(data) do
    raw = Object.get(data, "schema_version")

    cond do
      raw == nil ->
        {:ok, Object.put(data, "schema_version", @version)}

      not is_integer(raw) ->
        {:error,
         {:exception, "TypeError",
          "AgentProfile schema_version must be an integer, got #{Validators.py_type(raw)}."}}

      raw < 0 ->
        {:error, {:exception, "ValueError", "AgentProfile schema_version must be non-negative."}}

      raw > @version ->
        {:error,
         {:exception, "ValueError",
          "AgentProfile schema_version #{raw} is newer than supported version #{@version}."}}

      true ->
        step(raw, data)
    end
  end

  defp step(@version, data), do: {:ok, data}

  defp step(1, p) do
    p = Object.delete(p, "skills")

    p =
      if Object.get(p, "agent_kind", "openhands") == "openhands" and
           Object.get(p, "name") == @seed_name and Object.get(p, "revision", 0) in [0, false] and
           Object.get(p, "tools") == [],
         do: Object.put(p, "tools", nil),
         else: p

    step(2, Object.put(p, "schema_version", 2))
  end

  defp step(2, p) do
    p =
      if Object.get(p, "agent_kind", "openhands") == "openhands",
        do: Migrations.fold_retired(p),
        else: Migrations.drop_retired(p)

    step(3, Object.put(p, "schema_version", 3))
  end

  defp step(3, p), do: step(4, p |> Migrations.drop_retired() |> Object.put("schema_version", 4))

  defp step(version, _p),
    do:
      {:error,
       {:exception, "ValueError",
        "No migration registered for AgentProfile schema_version #{version}."}}

  @doc "`model_dump(mode=\"json\")`."
  def dump(profile), do: Model.dump(profile, :plaintext)

  ## Reading

  @doc """
  `list_summaries`: `{id, name, agent_kind, revision, llm_profile_ref,
  available_llm_profile_refs, mcp_server_refs}` (as an ordered object) per
  well-named, readable JSON object, in file-name order.
  """
  def summaries(dir) do
    locked(dir, fn ->
      for file <- json_files(dir),
          name = String.replace_suffix(file, ".json", ""),
          Regex.match?(@name, name),
          {:ok, %Object{} = data} <- [read_json(Path.join(dir, file))] do
        kind = Object.get(data, "agent_kind", "openhands")
        openhands? = kind == "openhands"

        PyJSON.object(
          id: Object.get(data, "id"),
          name: name,
          agent_kind: kind,
          revision: Object.get(data, "revision"),
          llm_profile_ref: if(openhands?, do: Object.get(data, "llm_profile_ref")),
          available_llm_profile_refs:
            if(openhands?, do: Object.get(data, "available_llm_profile_refs")),
          mcp_server_refs: Object.get(data, "mcp_server_refs")
        )
      end
    end)
  end

  defp read_json(path) do
    case File.read(path) do
      {:ok, bytes} -> PyErrors.json_loads(bytes)
      error -> error
    end
  end

  @doc "`name_for_id`: the first profile whose `str(id)` is `id`, or nil."
  def name_for_id(dir, id) do
    Enum.find_value(summaries(dir), fn s ->
      if py_str(Object.get(s, "id")) == id, do: Object.get(s, "name")
    end)
  end

  @doc "`str(value)` of a stored id, as Python compares them (nil for a container)."
  def py_str(value) when is_binary(value), do: value
  def py_str(nil), do: "None"
  def py_str(value) when is_boolean(value) or is_number(value), do: Validators.py_str(value)
  def py_str(value) when value in [:nan, :inf, :neg_inf], do: PyJSON.float_repr(value)
  def py_str(_value), do: nil

  @doc "`load(name)`: `{:ok, profile}`, `{:error, :not_found}` or `{:error, {:invalid, message}}`."
  def load(dir, name) do
    with {:ok, path} <- path(dir, name) do
      locked(dir, fn ->
        case File.read(path) do
          {:error, :enoent} ->
            {:error, :not_found}

          {:error, reason} ->
            failed(name, "[Errno] #{:file.format_error(reason)}: '#{path}'")

          {:ok, bytes} ->
            with {:ok, data} <- json(bytes),
                 {:ok, profile} <- validate(data) do
              {:ok, profile}
            else
              {:error, {:json, message}} -> failed(name, message)
              {:error, reason} -> failed(name, error_text(reason))
            end
        end
      end)
    end
  end

  defp json(bytes) do
    case PyErrors.json_loads(bytes) do
      {:ok, data} -> {:ok, data}
      {:error, :encoding} -> {:error, {:json, "'utf-8' codec can't decode the file"}}
      {:error, message} -> {:error, {:json, message}}
    end
  end

  defp failed(name, message),
    do: {:error, {:invalid, "Failed to load profile `#{name}`: #{message}"}}

  ## Writing

  @doc """
  `save(profile, max_profiles=...)`: under its own name (the file stem),
  overwriting a namesake; `{:error, :limit}` when creating one more would
  pass `max`.
  """
  def save(dir, profile, max \\ nil) do
    name = Model.get(profile, "name")

    with {:ok, path} <- path(dir, name) do
      payload = profile |> dump() |> Object.put("name", Path.basename(path, ".json"))

      locked(dir, fn ->
        if max != nil and not File.exists?(path) and count(dir) >= max,
          do: {:error, :limit},
          else: FileLock.atomic_write(path, PyJSON.encode_indented!(payload))
      end)
    end
  end

  defp count(dir) do
    Enum.count(json_files(dir), &Regex.match?(@name, String.replace_suffix(&1, ".json", "")))
  end

  @doc """
  `save_profile_preserving_identity`: an overwrite keeps the namesake's id
  and bumps its revision; a create mints a fresh id (the revision sent is
  kept).
  """
  def save_preserving_identity(dir, profile, max) do
    name = canonical(Model.get(profile, "name"))
    profile = Model.put(profile, "name", name)

    locked(dir, fn ->
      profile =
        case existing_identity(dir, name) do
          {id, rev} when id != nil ->
            profile |> Model.put("id", id) |> Model.put("revision", (rev || 0) + 1)

          _ ->
            Model.put(profile, "id", ActorBox.Wire.uuid4())
        end

      with :ok <- save(dir, profile, max), do: {:ok, profile}
    end)
  end

  # _existing_identity: (UUID(str(id)) or nil, revision if an int).
  defp existing_identity(dir, name) do
    Enum.find_value(summaries(dir), {nil, nil}, fn s ->
      if Object.get(s, "name") == name do
        rev =
          case Object.get(s, "revision") do
            rev when is_integer(rev) -> rev
            true -> 1
            false -> 0
            _ -> nil
          end

        {python_uuid(py_str(Object.get(s, "id"))), rev}
      end
    end)
  end

  # uuid.UUID(text): braces, `urn:` and `uuid:` and hyphens ignored, then
  # 32 hex digits.
  defp python_uuid(nil), do: nil
  defp python_uuid("None"), do: nil

  defp python_uuid(text) do
    hex =
      text
      |> String.replace("urn:", "")
      |> String.replace("uuid:", "")
      |> String.trim("{")
      |> String.trim("}")
      |> String.replace("-", "")

    if byte_size(hex) == 32 and hex =~ ~r/\A[0-9a-fA-F]+\z/ do
      <<a::binary-8, b::binary-4, c::binary-4, d::binary-4, e::binary-12>> = String.downcase(hex)
      Enum.join([a, b, c, d, e], "-")
    end
  end

  @doc "`delete(name)`: a no-op when absent."
  def delete(dir, name) do
    with {:ok, path} <- path(dir, name) do
      locked(dir, fn ->
        case File.rm(path) do
          :ok -> :ok
          {:error, :enoent} -> :ok
          {:error, reason} -> {:error, {:os, reason}}
        end
      end)
    end
  end

  @doc """
  `rename(old, new)`: the file moves and its `name` follows (a raw-JSON
  edit, so the id and revision stay). `:not_found`, `:exists`, or
  `{:invalid, message}` for JSON that does not parse.
  """
  def rename(dir, old_name, new_name) do
    with {:ok, old_path} <- path(dir, old_name),
         {:ok, new_path} <- path(dir, new_name) do
      locked(dir, fn ->
        cond do
          not File.exists?(old_path) ->
            {:error, :not_found}

          old_path == new_path ->
            :ok

          File.exists?(new_path) ->
            {:error, :exists}

          true ->
            case json(File.read!(old_path)) do
              {:ok, data} ->
                data =
                  if match?(%Object{}, data),
                    do: Object.put(data, "name", Path.basename(new_path, ".json")),
                    else: data

                with :ok <- FileLock.atomic_write(new_path, PyJSON.encode_indented!(data)),
                     do: File.rm(old_path)

              {:error, {:json, message}} ->
                {:error, {:invalid, message}}
            end
        end
      end)
    end
  end
end
