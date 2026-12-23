defmodule ActorBox.Profiles.AgentRefs do
  @moduledoc """
  The part of the SDK's `AgentProfileStore` that LLM profiles depend on
  (`openhands/sdk/profiles/agent_profile_store.py` and `profile_refs.py`):
  an OpenHands agent profile's `llm_profile_ref` and
  `available_llm_profile_refs` are soft foreign keys onto LLM profile names.
  Deleting an LLM profile that one cites is refused; renaming one rewrites
  the citations.

  Profiles are read as raw JSON, as `list_summaries` reads them: files with
  an invalid name, unreadable or corrupt JSON, or a non-object top level
  are skipped. Each operation holds the store's lock
  (`agent-profiles/.agent-profiles.lock`). The store itself, behind the
  agent-profile routes, is `ActorBox.Profiles.AgentStore`.
  """

  alias ActorBox.{FileLock, PyJSON}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Profiles.LLMStore

  @name ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/

  @doc "The store's directory under the profile directory (created, as the constructor does)."
  def dir(profile_dir) do
    dir = Path.join(profile_dir, "agent-profiles")
    File.mkdir_p(dir)
    dir
  end

  @doc "Run `fun` under the agent-profile store's lock."
  def locked(dir, fun),
    do:
      FileLock.with_lock(Path.join(dir, ".agent-profiles.lock"), fun,
        busy: "Profile store is busy. Please retry.",
        log: "[AgentProfile Store] Failed to acquire lock in"
      )

  @doc """
  `_scan_referrers`: the names of the OpenHands agent profiles citing
  `llm_name` (compared as store keys, so `foo.json` is `foo`), in file-name
  order. Hold the lock.
  """
  def referrers(dir, llm_name) do
    key = LLMStore.canonical(llm_name)

    for {name, data} <- summaries(dir),
        Object.get(data, "agent_kind", "openhands") == "openhands",
        Enum.any?(refs(data), &(LLMStore.canonical(&1) == key)),
        do: name
  end

  # _summary_llm_refs: the default ref, then the list's strings, deduplicated.
  defp refs(data) do
    default = Object.get(data, "llm_profile_ref")
    default = if is_binary(default), do: [default], else: []

    extra =
      case Object.get(data, "available_llm_profile_refs") do
        list when is_list(list) -> Enum.filter(list, &is_binary/1)
        _ -> []
      end

    Enum.uniq(default ++ extra)
  end

  # list_summaries, as {name, data} for the well-named JSON objects.
  defp summaries(dir) do
    dir
    |> File.ls!()
    |> Enum.filter(&String.ends_with?(&1, ".json"))
    |> Enum.sort()
    |> Enum.flat_map(fn file ->
      name = String.replace_suffix(file, ".json", "")

      with true <- Regex.match?(@name, name),
           {:ok, %Object{} = data} <- read(Path.join(dir, file)) do
        [{name, data}]
      else
        _ -> []
      end
    end)
  end

  defp read(path) do
    with {:ok, bytes} <- File.read(path), do: ActorBox.PyErrors.json_loads(bytes)
  end

  @doc """
  `_rewrite_refs`: every citation of `old_name` becomes `new_key`
  (`set_llm_profile_ref`, a raw-JSON rewrite of each citing file). Hold the
  lock.
  """
  # A file that cannot be read is skipped, as Python skips it; a write that
  # fails stops the cascade with the files before it rewritten, as Python's
  # raise does.
  def rewrite(dir, old_name, new_key) do
    dir
    |> referrers(old_name)
    |> Enum.reduce_while(:ok, fn name, :ok ->
      case set_ref(dir, name, new_key, old_name) do
        {:error, {:unhandled, _}} = error -> {:halt, error}
        _ -> {:cont, :ok}
      end
    end)
  end

  # set_llm_profile_ref(name, new_ref, old_ref=...).
  defp set_ref(dir, name, new_ref, old_ref) do
    path = Path.join(dir, name <> ".json")

    with {:ok, %Object{} = data} <- read(path),
         "openhands" <- Object.get(data, "agent_kind", "openhands") do
      default = Object.get(data, "llm_profile_ref")
      old_key = LLMStore.canonical(py_or(old_ref, default))
      rewrote_default = is_binary(default) and LLMStore.canonical(default) == old_key
      data = if rewrote_default, do: Object.put(data, "llm_profile_ref", new_ref), else: data

      data =
        case Object.get(data, "available_llm_profile_refs") do
          refs when is_list(refs) ->
            rewritten =
              Enum.map(refs, fn ref ->
                if is_binary(ref) and LLMStore.canonical(ref) == old_key, do: new_ref, else: ref
              end)

            rewritten =
              if rewrote_default and new_ref not in rewritten,
                do: [new_ref | rewritten],
                else: rewritten

            Object.put(data, "available_llm_profile_refs", Enum.uniq(rewritten))

          _ ->
            data
        end

      case FileLock.write_replace(path, PyJSON.encode_indented!(data)) do
        :ok -> :ok
        {:error, _reason, message} -> {:error, {:unhandled, message}}
      end
    end
  end

  # `old_ref or default_ref or ""`.
  defp py_or(old_ref, default) do
    cond do
      ActorBox.Settings.Validators.truthy?(old_ref) -> old_ref
      ActorBox.Settings.Validators.truthy?(default) -> default
      true -> ""
    end
  end
end
