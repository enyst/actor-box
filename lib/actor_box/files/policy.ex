defmodule ActorBox.Files.Policy do
  @moduledoc """
  The file access policy of the Python server's `file_access.py`
  (`FileAccessPolicy`, `file_access_policy(context)`): files are served only
  from inside the workspace root (`workspace_root`, default `workspace`),
  resolved; protected paths stay private even inside it.

  The protected paths are, resolved: `/proc`, `/sys`, `/dev`, the config
  file (`OPENHANDS_AGENT_SERVER_CONFIG_PATH`, default
  `workspace/openhands_agent_server_config.json`), the conversations and
  bash events directories, the settings and profile store (`profile_dir`:
  `OH_PERSISTENCE_DIR`, else `~/.openhands`), the workspace store
  (`OH_PERSISTENCE_DIR`, else `.openhands` next to the conversations
  directory), `OH_PERSISTENCE_DIR` itself, and the credentials that live in
  `HOME` (`.ssh`, `.aws`, ...).

  Paths are strings here, kept as `pathlib` keeps them: `pure/1` normalizes
  a path as `str(Path(s))` does, `resolve/1` as `Path(s).resolve()` does.
  `HOME` is read from the environment on each call, as `Path.home()` reads
  it.
  """

  alias ActorBox.{Config, Static}

  @outside "This file is outside the workspace folder, so it can't be read here"
  @protected "Path is not available for download"
  @system ["/proc", "/sys", "/dev"]
  @home_protected ~w(.ssh .gnupg .aws .azure .kube .docker .netrc .git-credentials
                     .config/gh .config/gcloud .openhands)
  @default_config_path "workspace/openhands_agent_server_config.json"

  defstruct root: "/", protected: []

  @type t :: %__MODULE__{root: String.t(), protected: [String.t()]}

  @doc "The text of a 403 for a path outside the root."
  def outside, do: @outside

  @doc "`file_access_policy(context)` for `config`."
  @spec current(Config.t()) :: t
  def current(config \\ Config.current()) do
    %__MODULE__{
      root: resolve(config.extra["workspace_root"] || "workspace"),
      protected: protected_paths(config)
    }
  end

  @doc "`policy.check(path)`: the resolved path, or the 400 or 403."
  def check(policy, path) do
    if absolute?(path),
      do: check_resolved(policy, resolve(path)),
      else: {:error, {:json, 400, %{detail: "Path must be absolute"}}}
  end

  @doc "`policy.check_resolved(resolved)`: `{:ok, resolved}` or the 403."
  def check_resolved(%__MODULE__{root: root, protected: protected}, resolved) do
    cond do
      root == "/" or not relative_to?(resolved, root) ->
        {:error, {:json, 403, %{detail: @outside}}}

      Enum.any?(protected, &relative_to?(resolved, &1)) ->
        {:error, {:json, 403, %{detail: @protected}}}

      true ->
        {:ok, resolved}
    end
  end

  @doc "`PurePath.is_relative_to`, on normalized absolute paths."
  def relative_to?(path, base) do
    path == base or base == "/" or String.starts_with?(path, base <> "/")
  end

  defp protected_paths(config) do
    home = home()
    persistence = persistence_env()
    conversations = config.extra["conversations_path"] || "workspace/conversations"

    candidates =
      @system ++
        [
          System.get_env("OPENHANDS_AGENT_SERVER_CONFIG_PATH", @default_config_path),
          conversations,
          config.extra["bash_events_dir"] || "workspace/bash_events",
          persistence || join(home, ".openhands"),
          persistence || join(parent(pure(conversations)), ".openhands"),
          System.get_env("OH_PERSISTENCE_DIR")
        ] ++ Enum.map(@home_protected, &join(home, &1))

    for path <- candidates, path not in [nil, ""], do: resolve(path)
  end

  # `get_user_persistence_dir()`'s environment override: `~` expanded, a
  # relative value anchored to the working directory.
  defp persistence_env do
    case System.get_env("OH_PERSISTENCE_DIR") do
      dir when dir in [nil, ""] -> nil
      dir -> dir |> expand_user() |> Path.absname()
    end
  end

  defp expand_user("~"), do: home()
  defp expand_user("~/" <> rest), do: join(home(), rest)
  defp expand_user(path), do: path

  @doc """
  `str(Path.home())`: `HOME` without trailing slashes (`/` when that leaves
  nothing), normalized; the account's home when `HOME` is unset.
  """
  def home do
    case System.get_env("HOME") do
      nil ->
        System.user_home!()

      home ->
        case String.trim_trailing(home, "/") do
          "" -> "/"
          trimmed -> pure(trimmed)
        end
    end
  end

  @doc """
  `str(PurePosixPath(path))`: empty and `.` parts dropped, `..` kept, no
  trailing slash, exactly two leading slashes kept; `.` for nothing.
  """
  def pure(path) do
    root =
      cond do
        String.starts_with?(path, "//") and not String.starts_with?(path, "///") -> "//"
        String.starts_with?(path, "/") -> "/"
        true -> ""
      end

    parts = path |> String.split("/") |> Enum.reject(&(&1 in ["", "."]))

    case root <> Enum.join(parts, "/") do
      "" -> "."
      normalized -> normalized
    end
  end

  @doc "`Path(path).is_absolute()`."
  def absolute?(path), do: String.starts_with?(path, "/")

  @doc "`str(Path(path).parent)`, for a normalized path."
  def parent(path) do
    case String.split(path, "/") do
      [_single] ->
        "."

      parts ->
        case Enum.drop(parts, -1) do
          [""] -> "/"
          ["", ""] -> "//"
          rest -> Enum.join(rest, "/")
        end
    end
  end

  @doc "`Path(path).name`, for a normalized path."
  def name(path) do
    case path do
      "/" -> ""
      "//" -> ""
      "." -> ""
      _ -> path |> String.split("/") |> List.last()
    end
  end

  @doc "`str(Path(base) / name)`, for a normalized base."
  def join(base, name), do: pure(base <> "/" <> name)

  @doc """
  `str(Path(path).resolve())`: absolute (against the working directory) and
  with every existing symlink resolved, as `os.path.realpath` does when not
  strict.
  """
  def resolve(path), do: Static.realpath(Path.absname(pure(path)))
end
