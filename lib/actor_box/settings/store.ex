defmodule ActorBox.Settings.Store do
  @moduledoc """
  `settings.json` as the Python server's `FileSettingsStore` reads and
  writes it (`openhands/agent_server/persistence/store.py`), so either
  server can pick up the other's file.

  - The directory is created owner-only (0700, every missing level) and
    chmodded 0700; the file is written owner-only (0600).
  - Writes are atomic: a temporary file named as Python names it
    (`settings.tmp.<pid>.<8 hex>`), created exclusively, then renamed over
    the file. The content is `json.dump(data, f, indent=2)`'s.
  - With a cipher, secrets are encrypted on save (`cipher_context`) and
    decrypted on load; without one they are saved in plaintext, as Python
    does (with a warning).
  - `load/2` reports every unreadable state as `nil`, like Python's
    `load()`, except file-system errors; `load_existing/2` tells a missing
    file (`nil`) from an unreadable one (`{:unreadable, reason}` with
    reason `:parse`, `:validation` or `:decryption`, Python's
    `SettingsFileUnreadableError`). `strict: true` refuses a secret no
    configured key can decrypt instead of reading it as unset.

  Locking: Python holds an exclusive `flock` on `.settings.lock` around
  `update` and `reencrypt`, against other processes. actor-box creates the
  same lock file (0600) and serializes those read-modify-write cycles
  inside the BEAM with `:global.trans/4` on the lock path, which is what
  matters for one actor-box process. It takes no `flock` (Erlang has no
  portable one), so it does not exclude a Python server writing the same
  directory at the same moment; neither server is meant to share a
  directory with a live other.
  """

  require Logger

  alias ActorBox.{Cipher, PyJSON}
  alias ActorBox.Settings.Model

  defstruct [:dir, :cipher, filename: "settings.json"]

  @type t :: %__MODULE__{dir: Path.t(), cipher: Cipher.t() | nil, filename: String.t()}

  @key_hint "restore the key it was saved under as OH_SECRET_KEY, or add it to OH_PREVIOUS_SECRET_KEYS"
  @windows_reserved ~w(CON PRN AUX NUL COM1 COM2 COM3 COM4 COM5 COM6 COM7 COM8 COM9
                       LPT1 LPT2 LPT3 LPT4 LPT5 LPT6 LPT7 LPT8 LPT9)

  @doc """
  A store for `dir`. Raises `ArgumentError` for a filename Python's
  `_validate_filename` refuses.
  """
  def new(dir, cipher \\ nil, filename \\ "settings.json") do
    validate_filename!(filename)
    %__MODULE__{dir: dir, cipher: cipher, filename: filename}
  end

  @doc """
  The base directory of the settings store, as `get_user_persistence_dir()`:
  `OH_PERSISTENCE_DIR` (with `~` expanded, a relative one anchored to the
  working directory), otherwise `~/.openhands`.
  """
  def default_dir do
    case System.get_env("OH_PERSISTENCE_DIR") do
      dir when dir not in [nil, ""] -> Path.expand(dir)
      _ -> Path.join(System.user_home!(), ".openhands")
    end
  end

  def path(%__MODULE__{dir: dir, filename: filename}), do: Path.join(dir, filename)
  defp lock_path(%__MODULE__{dir: dir}), do: Path.join(dir, ".settings.lock")

  @doc """
  `FileSettingsStore.load(strict=...)`: `{:ok, settings}`, `{:ok, nil}` when
  the file is missing or cannot be parsed, validated or (strictly)
  decrypted, `{:error, posix}` when it cannot be read.
  """
  def load(store, opts \\ []) do
    case read(store, Keyword.get(opts, :strict, false)) do
      {:ok, settings} ->
        {:ok, settings}

      :missing ->
        {:ok, nil}

      {:file_error, reason} ->
        Logger.error("Cannot access settings file: #{inspect(reason)}")
        {:error, reason}

      {:unreadable, reason, _detail} ->
        Logger.error("Failed to load settings (#{reason})")
        {:ok, nil}
    end
  end

  @doc """
  `FileSettingsStore.load_existing(strict=...)`: `{:ok, settings}`, `{:ok,
  nil}` when the file is missing, `{:error, {:unreadable, reason}}` when it
  exists but cannot be parsed, validated or (strictly) decrypted, and
  `{:error, posix}` when it cannot be read.
  """
  def load_existing(store, opts \\ []) do
    case read(store, Keyword.get(opts, :strict, false)) do
      {:ok, settings} ->
        {:ok, settings}

      :missing ->
        {:ok, nil}

      {:file_error, reason} ->
        {:error, reason}

      {:unreadable, reason, _detail} ->
        # Only the path and the failure class: a validation error carries
        # the offending input, plaintext when there is no cipher.
        Logger.error("Settings file #{path(store)} exists but cannot be read (#{reason})")
        {:error, {:unreadable, reason}}
    end
  end

  # FileSettingsStore._read, with Python's failure classes.
  defp read(store, strict) do
    case File.read(path(store)) do
      {:ok, bytes} ->
        case decode(bytes) do
          {:ok, data} ->
            context = if store.cipher, do: %{cipher: store.cipher, strict: strict}, else: %{}

            case Model.from_persisted(data, context) do
              {:ok, settings} -> {:ok, settings}
              {:error, {:decryption, message}} -> {:unreadable, :decryption, message}
              {:error, other} -> {:unreadable, :validation, other}
            end

          {:error, detail} ->
            {:unreadable, :parse, detail}
        end

      {:error, :enoent} ->
        :missing

      {:error, reason} ->
        {:file_error, reason}
    end
  end

  # json.load on a file opened as UTF-8: a BOM is not skipped (Python
  # refuses it), and invalid UTF-8 is a UnicodeDecodeError.
  @doc false
  def decode(<<0xEF, 0xBB, 0xBF, _::binary>>), do: {:error, :bom}
  def decode(bytes), do: PyJSON.decode(bytes)

  @doc """
  `FileSettingsStore.save`: encrypted secrets with a cipher, plaintext
  without, written atomically and owner-only. Takes no lock (as in Python;
  `update/2` does).
  """
  def save(store, %Model{} = settings) do
    with :ok <- ensure_secure_directory(store.dir) do
      atomic_write(path(store), encode(settings, store.cipher))
    end
  end

  @doc "The bytes `save/2` writes for `settings` under `cipher`."
  def encode(settings, cipher) do
    mode =
      if cipher do
        {:encrypted, cipher}
      else
        if has_secret?(settings) do
          Logger.warning(
            "Saving settings with secrets in PLAINTEXT (no cipher configured). " <>
              "Configure OH_SECRET_KEY for production deployments."
          )
        end

        :plaintext
      end

    settings |> Model.dump(mode) |> PyJSON.encode_indented!()
  end

  # PersistedSettings.has_any_secret: whether any secret in agent_settings
  # has a non-empty value.
  defp has_secret?(settings) do
    plain = Model.dump(Model.get(settings, "agent_settings"), :plaintext)
    redacted = Model.dump(Model.get(settings, "agent_settings"), :redact)
    plain != redacted
  end

  @doc """
  `FileSettingsStore.update`: under the lock, load strictly (a missing file
  starts from the defaults), apply `fun`, save. Refuses to overwrite a file
  it cannot read: `{:error, {:refused, message}}`.
  """
  def update(store, fun) when is_function(fun, 1) do
    with_lock(store, fn ->
      case load_existing(store, strict: true) do
        {:ok, settings} ->
          updated = fun.(settings || Model.default() |> elem(1))

          case save(store, updated) do
            :ok -> {:ok, updated}
            error -> error
          end

        {:error, {:unreadable, _}} ->
          {:error,
           {:refused,
            "Cannot load settings from #{path(store)}. File may be corrupted or encrypted with a different key (#{@key_hint}). Refusing to overwrite with defaults to prevent data loss."}}

        {:error, _} = error ->
          error
      end
    end)
  end

  @doc """
  `FileSettingsStore.reencrypt`: rewrite the file when a secret in it is
  under a previous key. `{:ok, true}` when rewritten; `{:ok, false}` when
  nothing is stale or a value cannot be decrypted with any key.
  """
  def reencrypt(store) do
    with_lock(store, fn ->
      if stale_token?(store) do
        case load(store, strict: true) do
          {:ok, nil} ->
            {:ok, false}

          {:ok, settings} ->
            with :ok <- save(store, settings), do: {:ok, true}

          error ->
            error
        end
      else
        {:ok, false}
      end
    end)
  end

  @doc "`SettingsStore.experimental_features`: the saved switches, as saved now."
  def experimental_features(store) do
    case load(store) do
      {:ok, %Model{} = settings} ->
        settings |> Model.get("experimental_features") |> Map.get(:pairs) |> Map.new()

      {:ok, nil} ->
        %{}

      {:error, _} = error ->
        error
    end
  end

  defp stale_token?(%__MODULE__{cipher: %Cipher{previous: [_ | _]} = cipher} = store) do
    with {:ok, bytes} <- File.read(path(store)),
         {:ok, data} <- decode(bytes) do
      stale?(cipher, data)
    else
      _ -> false
    end
  end

  defp stale_token?(_store), do: false

  defp stale?(cipher, s) when is_binary(s),
    do: String.starts_with?(s, Cipher.token_prefix()) and not Cipher.current?(cipher, s)

  defp stale?(cipher, %PyJSON.Object{pairs: pairs}),
    do: Enum.any?(pairs, fn {_, v} -> stale?(cipher, v) end)

  defp stale?(cipher, list) when is_list(list), do: Enum.any?(list, &stale?(cipher, &1))
  defp stale?(_cipher, _), do: false

  ## Files

  defp with_lock(store, fun), do: with_file_lock(store.dir, lock_path(store), fun)

  @doc false
  # The secure directory and the lock file (`lock_path`) made as
  # `_file_lock` makes them, then `fun` run alone among the callers that
  # lock the same path inside this BEAM.
  def with_file_lock(dir, lock_path, fun) do
    with :ok <- ensure_secure_directory(dir),
         :ok <- touch_lock(lock_path) do
      :global.trans({{__MODULE__, Path.expand(lock_path)}, self()}, fun, [node()], :infinity)
    end
  end

  defp touch_lock(path) do
    if File.exists?(path) do
      :ok
    else
      case File.open(path, [:write, :exclusive]) do
        {:ok, io} ->
          File.close(io)
          File.chmod(path, 0o600)

        {:error, :eexist} ->
          :ok

        error ->
          error
      end
    end
  end

  # _ensure_secure_directory: every missing level created 0700, then the
  # directory itself chmodded 0700 (a failure there is only logged).
  @doc false
  def ensure_secure_directory(dir) do
    missing =
      dir
      |> Path.expand()
      |> Stream.iterate(&Path.dirname/1)
      |> Enum.take_while(&(not File.exists?(&1)))
      |> Enum.reverse()

    result =
      Enum.reduce_while(missing, :ok, fn level, :ok ->
        case File.mkdir(level) do
          ok when ok in [:ok, {:error, :eexist}] -> {:cont, File.chmod(level, 0o700) && :ok}
          error -> {:halt, error}
        end
      end)

    with :ok <- result do
      case File.chmod(dir, 0o700) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning("Failed to set permissions on #{dir}: #{inspect(reason)}")
      end

      :ok
    end
  end

  @doc false
  # _atomic_write_json: an exclusive temporary file, owner-only before any
  # byte is written, renamed over the target.
  def atomic_write(path, bytes) do
    suffix = ".tmp.#{System.pid()}.#{Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)}"
    tmp = with_suffix(path, suffix)

    result =
      with {:ok, io} <- File.open(tmp, [:write, :exclusive, :binary]),
           :ok <- chmod_then_write(tmp, io, bytes) do
        File.rename(tmp, path)
      end

    if result != :ok, do: File.rm(tmp)
    result
  end

  defp chmod_then_write(tmp, io, bytes) do
    with :ok <- File.chmod(tmp, 0o600),
         :ok <- IO.binwrite(io, bytes) do
      File.close(io)
    else
      error ->
        File.close(io)
        error
    end
  end

  # pathlib's with_suffix: the last suffix of the name replaced.
  defp with_suffix(path, suffix) do
    name = Path.basename(path)

    stem =
      case :binary.matches(name, ".") do
        [] ->
          name

        matches ->
          if elem(List.last(matches), 0) == 0,
            do: name,
            else: binary_part(name, 0, elem(List.last(matches), 0))
      end

    Path.join(Path.dirname(path), stem <> suffix)
  end

  defp validate_filename!(filename) do
    basename = filename |> String.split(".") |> hd() |> String.upcase()

    cond do
      filename == "" ->
        raise ArgumentError, "filename must not be empty"

      String.contains?(filename, ["/", "\\"]) ->
        raise ArgumentError, "filename must not contain path separators"

      String.starts_with?(filename, ".") ->
        raise ArgumentError, "filename must not start with '.'"

      String.contains?(filename, <<0>>) ->
        raise ArgumentError, "filename must not contain null bytes"

      String.ends_with?(filename, [".", " "]) ->
        raise ArgumentError, "filename must not end with '.' or space"

      basename in @windows_reserved ->
        raise ArgumentError, "filename '#{filename}' uses a reserved name"

      true ->
        :ok
    end
  end
end
