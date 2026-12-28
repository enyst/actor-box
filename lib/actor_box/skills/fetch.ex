defmodule ActorBox.Skills.Fetch do
  @moduledoc """
  `openhands.sdk.extensions.fetch`: an extension source (`github:owner/repo[/path]`,
  a git URL, or a local path) parsed, and fetched to a local directory with
  the commit it resolved to (`fetch_with_resolution`). A remote source is
  cloned into `<cache_dir>/<repo>-<sha256(url)[:16]>` with
  `ActorBox.Skills.GitCache`.

  Errors are `{:error, message}` (`ExtensionFetchError`), or
  `{:not_implemented, what}` for what `GitCache` does not port.
  """

  alias ActorBox.Skills.{GitCache, Paths}

  @url_scheme ~r/^[A-Za-z][A-Za-z0-9+.-]*:\/\//

  @doc "`parse_extension_source(source)`: `{:ok, type, url}` with type `:local`, `:git` or `:github`."
  def parse_source(source) do
    source = py_strip(source)

    cond do
      String.starts_with?(source, "github:") ->
        with {:ok, repo, _} <- split_github(source),
             do:
               {:ok, :github, "https://github.com/#{String.replace_suffix(repo, ".git", "")}.git"}

      git_url?(source) ->
        {:ok, :git, normalize_git_url(source)}

      local_path_source?(source) ->
        {:ok, :local, source}

      String.contains?(source, "/") and not String.contains?(source, "://") ->
        {:ok, :local, source}

      true ->
        {:error,
         "Unable to parse extension source: #{source}. " <>
           "Expected formats: 'github:owner/repo', git URL, or local path"}
    end
  end

  @doc "`resolve_extension_source(source, repo_path)`: `{:ok, type, url, repo_path}`."
  def resolve_source(source, repo_path) do
    with {:ok, type, url} <- parse_source(source) do
      if type == :github do
        {:ok, _, subpath} = split_github(source)

        cond do
          subpath == nil ->
            {:ok, type, url, repo_path}

          repo_path not in [nil, ""] ->
            {:error,
             "GitHub shorthand #{source} already names a subdirectory; do not also pass repo_path"}

          true ->
            {:ok, type, url, subpath}
        end
      else
        {:ok, type, url, repo_path}
      end
    end
  end

  defp split_github(source) do
    rest = source |> py_strip() |> String.replace_prefix("github:", "")
    {owner, rest} = partition(rest)
    {repo, subpath} = partition(rest)

    if owner == "" or repo == "" do
      {:error,
       "Invalid GitHub shorthand format: #{source}. Expected format: github:owner/repo[/path]"}
    else
      subpath = String.trim(subpath, "/")
      {:ok, "#{owner}/#{repo}", if(subpath == "", do: nil, else: subpath)}
    end
  end

  defp partition(text) do
    case String.split(text, "/", parts: 2) do
      [a, b] -> {a, b}
      [a] -> {a, ""}
    end
  end

  @doc "`is_git_url(source)`."
  def git_url?(source) do
    String.starts_with?(source, ["https://", "http://", "ssh://", "git://", "file://"]) or
      Regex.match?(~r/^[\w.-]+@[\w.-]+:/u, source)
  end

  @doc "`normalize_git_url(url)`: an HTTP(S) URL ends in `.git` (not Azure DevOps `/_git/`)."
  def normalize_git_url(url) do
    if String.starts_with?(url, ["https://", "http://"]) and not String.ends_with?(url, ".git") do
      url = String.trim_trailing(url, "/")

      cond do
        String.ends_with?(url, ".git") -> url
        String.contains?(URI.parse(url).path || "", "/_git/") -> url
        true -> url <> ".git"
      end
    else
      url
    end
  end

  # is_local_path_source(source)
  defp local_path_source?(source) do
    value = py_strip(source)

    cond do
      value == "" -> false
      String.starts_with?(value, ["file://", "~", "."]) -> true
      String.starts_with?(value, ["/", "\\"]) -> true
      Regex.match?(~r/^[A-Za-z]:[\\\/]/, value) -> true
      true -> String.contains?(value, "\\") and not Regex.match?(@url_scheme, value)
    end
  end

  @doc "`extract_repo_name(source)`: a directory-safe name, at most 32 characters."
  def extract_repo_name(source) do
    name =
      Enum.find_value(
        ["github:", "https://", "http://", "git://", "file://"],
        source,
        fn prefix ->
          if String.starts_with?(source, prefix), do: String.replace_prefix(source, prefix, "")
        end
      )

    name =
      with true <- String.contains?(name, "@") and String.contains?(name, ":"),
           [head, tail] <- String.split(name, ":", parts: 2),
           false <- String.contains?(head, "/") do
        tail
      else
        _ -> name
      end

    name =
      name
      |> String.trim_trailing("/")
      |> String.replace_suffix(".git", "")
      |> String.split("/")
      |> List.last()

    name = Regex.replace(~r/[^a-zA-Z0-9_-]/u, name, "-")
    name = name |> then(&Regex.replace(~r/-+/, &1, "-")) |> String.trim("-")
    if name == "", do: "repo", else: String.slice(name, 0, 32)
  end

  @doc "`get_cache_path(source, cache_dir)`."
  def cache_path(url, cache_dir) do
    hash = :crypto.hash(:sha256, url) |> Base.encode16(case: :lower) |> binary_part(0, 16)
    Path.join(cache_dir, "#{extract_repo_name(url)}-#{hash}")
  end

  @doc """
  `fetch_with_resolution(source, cache_dir, ref, update=True, repo_path)`:
  `{:ok, path, resolved_ref}` (`nil` for a local source).
  """
  def fetch(source, cache_dir, ref, repo_path) do
    with {:ok, type, url, repo_path} <- resolve_source(source, repo_path) do
      if type == :local do
        local = url |> Path.expand() |> Paths.resolve()

        if File.exists?(local) do
          with {:ok, path} <- apply_subpath(local, repo_path, "local source '#{source}'"),
               do: {:ok, path, nil}
        else
          {:error, "Local extension path does not exist: #{local}"}
        end
      else
        fetch_remote(url, cache_dir, ref, repo_path, source)
      end
    end
  end

  defp fetch_remote(url, cache_dir, ref, subpath, source) do
    repo = cache_path(url, cache_dir)
    File.mkdir_p!(cache_dir)

    if ref in [nil, ""] and GitCache.cloned?(repo) do
      {:not_implemented, "updating a cached clone without a ref (_update_repository)"}
    else
      case GitCache.clone_or_update(url, repo, ref) do
        nil ->
          {:error, "Failed to fetch extension from #{GitCache.redact(source)}"}

        _ ->
          resolved =
            case GitCache.head_commit(repo) do
              {:ok, sha} -> sha
              {:error, _} -> ref || "HEAD"
            end

          with {:ok, path} <- apply_subpath(repo, subpath, "extension repository"),
               do: {:ok, path, resolved}
      end
    end
  end

  defp apply_subpath(base, subpath, _context) when subpath in [nil, ""], do: {:ok, base}

  defp apply_subpath(base, subpath, context) do
    final = Paths.py(Path.join(base, String.trim(subpath, "/")))

    cond do
      not Paths.relative?(Paths.resolve(final), Paths.resolve(base)) ->
        {:error, "Subdirectory '#{subpath}' escapes #{context}"}

      not File.exists?(final) ->
        {:error, "Subdirectory '#{subpath}' not found in #{context}"}

      true ->
        {:ok, final}
    end
  end

  defp py_strip(text), do: ActorBox.Settings.Validators.py_strip(text)
end
