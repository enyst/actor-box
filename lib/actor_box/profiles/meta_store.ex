defmodule ActorBox.Profiles.MetaStore do
  @moduledoc """
  The SDK's `MetaProfileStore` (`openhands/sdk/llm/meta_profile_store.py`):
  one JSON file per model-routing configuration (`MetaProfile`) in
  `<profile dir>/meta-profiles/<name>.json`.

  - Names match `^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$`; `x.json` addresses
    meta-profile `x`.
  - Saved as `json.dumps(model_dump(mode="json"), indent=2)` through a 0600
    temporary file. Only save and delete take the store's lock
    (`.meta-profiles.lock`); reads do not.
  - Summaries skip files whose JSON does not parse or is not an object.

  Errors: `:not_found`, `{:invalid, message}` (Python's `Invalid`, a 400),
  `:limit`.
  """

  alias ActorBox.{FileLock, PyErrors, PyJSON}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.{Model, Validators}

  @name ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/

  @doc "The store's directory (created, as the constructor does)."
  def dir(profile_dir) do
    dir = Path.join(profile_dir, "meta-profiles")
    File.mkdir_p(dir)
    dir
  end

  defp locked(dir, fun),
    do:
      FileLock.with_lock(Path.join(dir, ".meta-profiles.lock"), fun,
        busy: "Meta-profile store is busy. Please retry.",
        log: "[Meta-profile Store] Failed to acquire lock within"
      )

  defp path(dir, name) do
    clean = String.replace_suffix(name, ".json", "")

    if Regex.match?(@name, clean),
      do: {:ok, Path.join(dir, clean <> ".json")},
      else:
        {:error,
         {:invalid,
          "Invalid meta-profile name: #{Validators.py_repr(name)}. Names must be 1-64 characters, start with a letter or digit, and contain only letters, digits, '.', '_', or '-'."}}
  end

  @doc "`list()`: the well-named stems, sorted."
  def names(dir) do
    case File.ls(dir) do
      {:ok, files} ->
        files
        |> Enum.filter(&String.ends_with?(&1, ".json"))
        |> Enum.map(&String.replace_suffix(&1, ".json", ""))
        |> Enum.filter(&Regex.match?(@name, &1))
        |> Enum.sort()

      _ ->
        []
    end
  end

  @doc "`load(name)` from the store under `profile_dir`."
  def load(profile_dir, name) do
    dir = dir(profile_dir)

    with {:ok, path} <- path(dir, name) do
      case File.read(path) do
        {:error, :enoent} ->
          {:error, :not_found}

        {:error, reason} ->
          failed(name, "[Errno] #{:file.format_error(reason)}: '#{path}'")

        {:ok, bytes} ->
          case PyErrors.json_loads(bytes) do
            {:ok, data} ->
              case Model.validate("MetaProfile", data) do
                {:ok, meta} ->
                  {:ok, meta}

                {:error, {:validation, errors}} ->
                  failed(name, PyErrors.validation_error("MetaProfile", errors))

                {:error, {:exception, _type, message}} ->
                  failed(name, message)
              end

            {:error, :encoding} ->
              failed(name, "'utf-8' codec can't decode the file")

            {:error, message} ->
              failed(name, message)
          end
      end
    end
  end

  defp failed(name, message),
    do: {:error, {:invalid, "Failed to load meta-profile `#{name}`: #{message}"}}

  @doc "`save(name, meta_profile, max_profiles=...)`."
  def save(profile_dir, name, meta, max) do
    dir = dir(profile_dir)

    with {:ok, path} <- path(dir, name) do
      locked(dir, fn ->
        if not File.exists?(path) and length(names(dir)) >= max,
          do: {:error, :limit},
          else: FileLock.atomic_write(path, PyJSON.encode_indented!(Model.dump(meta, :plaintext)))
      end)
    end
  end

  @doc "`delete(name)`: a no-op when absent."
  def delete(profile_dir, name) do
    dir = dir(profile_dir)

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

  @doc "`list_summaries`: `{name, classifier_model, num_classes}` per readable object."
  def summaries(profile_dir) do
    dir = dir(profile_dir)

    for name <- names(dir),
        {:ok, %Object{} = data} <- [read(Path.join(dir, name <> ".json"))] do
      classes = Object.get(data, "classes")

      PyJSON.object(
        name: name,
        classifier_model: Object.get(data, "classifier_model"),
        num_classes: if(is_list(classes), do: length(classes), else: 0)
      )
    end
  end

  defp read(path) do
    with {:ok, bytes} <- File.read(path), do: PyErrors.json_loads(bytes)
  end
end
