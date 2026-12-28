defmodule ActorBox.Skills.GitCache do
  @moduledoc """
  The SDK's cached Git clone (`openhands/sdk/git/cached_repo.py`), as the
  public skills loader uses it: `try_cached_clone_or_update(url, repo_path,
  ref=ref, update=True, strict=False)` and `GitHelper.requested_ref_is_pinned`
  (`is_skills_repo_pinned`). The same `git` commands with the same
  arguments, working directories and timeouts, under the same `flock` on
  `<repo>.lock` (30 seconds), so this server and the Python one can share
  `~/.openhands/cache/skills/public-skills`.

  A clone is shallow (`git clone --depth 1`); a requested branch or tag is
  probed with `git ls-remote --exit-code --refs origin refs/heads/<ref>
  refs/tags/<ref>`, fetched (`--no-tags`, `--depth 1` on a shallow clone),
  cached as `refs/remotes/origin/<branch>` or `refs/tags/<tag>`, checked out
  detached, and a branch remembered in `openhands.requested-branch`. An
  object ID is fetched directly. When the remote cannot be reached, a
  matching cached ref is used; a ref the remote confirms missing fails.

  Without a ref, a missing clone is cloned and used as it is, and an
  existing one is updated as `_update_repository` does: the branch an
  earlier request selected is fetched again (tags followed); otherwise
  `git fetch origin`, then a local branch is reset to `origin/<branch>`
  (fetched explicitly when the remote's refspecs do not map it) and a
  detached HEAD moves to the default branch's commit. Outside strict mode
  a failed fetch keeps the cached checkout.
  """

  require Logger

  alias ActorBox.FileLock

  @full_sha ~r/^[0-9a-fA-F]{40}$/
  @short_sha ~r/^[0-9a-fA-F]{4,39}$/
  @heads "refs/heads/"
  @tags "refs/tags/"
  @remotes "refs/remotes/origin/"
  @requested_branch "openhands.requested-branch"
  @symbolic ~w(HEAD refs/heads/HEAD origin/HEAD refs/remotes/origin/HEAD)
  @with_timeout ~S(t="$1"; g="$2"; shift 2; exec "$0" -s KILL "$t" "$g" "$@" 2>"$GIT_ERR_FILE")

  @doc """
  `try_cached_clone_or_update(url, repo_path, ref=ref, update=True)`: the
  repository's path, or `nil` (logged) when Git fails or the lock wait runs
  out. Option `strict: true` (`strict=True`): a ref the remote cannot
  refresh fails instead of falling back to the matching cached ref.
  """
  def clone_or_update(url, repo_path, ref, opts \\ []) do
    Process.put(:git_cache_strict, Keyword.get(opts, :strict, false))
    File.mkdir_p!(Path.dirname(repo_path))
    lock = Path.join(Path.dirname(repo_path), Path.basename(repo_path) <> ".lock")

    try do
      FileLock.with_lock(lock, fn -> do_clone_or_update(url, repo_path, ref) end,
        busy: "Timed out waiting for lock on #{repo_path} after 30s",
        log: "[Skills] Failed to acquire lock within"
      )
    rescue
      FileLock.Busy ->
        Logger.warning("Timed out waiting for lock on #{repo_path} after 30s")
        nil
    catch
      {:git_error, error} ->
        Logger.warning("Git operation failed: #{error.message}")
        nil
    end
  after
    Process.delete(:git_cache_strict)
  end

  @doc "Whether `repo_path` holds a clone (`<repo>/.git` exists)."
  def cloned?(repo_path),
    do: File.exists?(repo_path) and File.exists?(Path.join(repo_path, ".git"))

  @doc "`GitHelper.get_head_commit(repo_path)`: `{:ok, sha}` or `{:error, message}`."
  def head_commit(repo_path) do
    case catch_git(fn -> git!(["rev-parse", "HEAD"], repo_path, 10) end) do
      {:ok, sha} -> {:ok, sha}
      {:error, error} -> {:error, error.message}
    end
  end

  defp do_clone_or_update(url, repo_path, ref) do
    no_ref = ref in [nil, ""]

    cond do
      cloned?(repo_path) and no_ref ->
        update_repository(repo_path)

      cloned?(repo_path) ->
        checkout_requested_ref(repo_path, ref)

      true ->
        Logger.info("Cloning repository from #{redact(url)}")
        if File.exists?(repo_path), do: File.rm_rf!(repo_path)
        git!(["clone", "--depth", "1", url, repo_path], nil, 120)
        unless no_ref, do: checkout_requested_ref(repo_path, ref)
    end

    repo_path
  end

  # _update_repository(repo_path, git, strict)
  defp update_repository(repo) do
    strict = Process.get(:git_cache_strict, false)

    requested =
      case catch_git(fn -> git!(["config", "--get", @requested_branch], repo, 10, true) end) do
        {:ok, branch} -> branch
        {:error, %{exit_code: 1}} -> nil
        {:error, error} -> throw({:git_error, error})
      end

    continue? =
      if requested do
        case catch_git(fn ->
               with_follow_tags(fn -> checkout_requested_ref(repo, requested) end)
             end) do
          {:ok, _} ->
            false

          {:error, error} when strict ->
            throw({:git_error, error})

          {:error, %{exit_code: 2}} ->
            clear_requested_branch(repo)
            true

          {:error, error} ->
            Logger.warning(
              "Failed to update requested branch: #{error.message}. Using the cached version."
            )

            false
        end
      else
        true
      end

    if continue? and fetch_all(repo, strict), do: update_branch(repo, strict)
  end

  defp fetch_all(repo, strict) do
    case catch_git(fn -> git!(["fetch", "origin"], repo, 60) end) do
      {:ok, _} ->
        true

      {:error, error} when strict ->
        throw({:git_error, error})

      {:error, error} ->
        Logger.warning("Failed to fetch updates: #{error.message}. Using cached version.")
        false
    end
  end

  defp update_branch(repo, strict) do
    case git!(["rev-parse", "--abbrev-ref", "HEAD"], repo, 10) do
      "HEAD" ->
        recover_from_detached_head(repo)

      branch ->
        fetched =
          if needs_explicit_branch_fetch?(repo, branch) do
            case catch_git(fn ->
                   with_follow_tags(fn -> fetch_requested_ref(repo, @heads <> branch, 60) end)
                 end) do
              {:ok, _} ->
                true

              {:error, error} when strict ->
                throw({:git_error, error})

              {:error, error} ->
                Logger.warning(
                  "Failed to fetch requested ref #{redact(@heads <> branch)}: #{error.message}. Using cached version."
                )

                false
            end
          else
            true
          end

        if fetched do
          case catch_git(fn -> git!(["reset", "--hard", "origin/" <> branch], repo, 30) end) do
            {:ok, _} ->
              :ok

            {:error, error} ->
              Logger.warning(
                "Failed to reset to origin/#{branch}: #{error.message}. Using cached version."
              )
          end
        end
    end
  end

  defp recover_from_detached_head(repo) do
    default =
      case catch_git(fn -> git!(["symbolic-ref", "refs/remotes/origin/HEAD"], repo, 10) end) do
        {:ok, @remotes <> branch} -> branch
        _ -> nil
      end

    commit = default && resolve_local_requested_ref(repo, @remotes <> default, 10)

    cond do
      default == nil ->
        Logger.warning(
          "Repository is in detached HEAD state and default branch could not be determined. " <>
            "Specify a ref explicitly to update, or the cached version will be used as-is."
        )

      commit == nil ->
        Logger.warning(
          "Repository is in detached HEAD state and the default branch commit could not be " <>
            "resolved. The cached version will be used as-is."
        )

      true ->
        case catch_git(fn -> git!(["checkout", "--force", "--detach", commit], repo, 30) end) do
          {:ok, _} ->
            :ok

          {:error, error} ->
            Logger.warning(
              "Failed to checkout the default branch commit: #{error.message}. Using cached version."
            )
        end
    end
  end

  # GitHelper.needs_explicit_branch_fetch: no refspec maps the branch to
  # origin's, and none excludes it.
  defp needs_explicit_branch_fetch?(repo, branch) do
    case catch_git(fn -> git!(["config", "--get-all", "remote.origin.fetch"], repo, 10, true) end) do
      {:ok, configured} ->
        specs = String.split(configured, ["\r\n", "\n", "\r"], trim: true)
        source = @heads <> branch

        excluded =
          Enum.any?(specs, fn spec ->
            spec = String.replace_prefix(spec, "+", "")

            String.starts_with?(spec, "^") and
              match_ref_pattern(String.replace_prefix(spec, "^", ""), source) != nil
          end)

        mapped =
          Enum.any?(specs, fn spec ->
            spec = String.replace_prefix(spec, "+", "")

            with false <- String.starts_with?(spec, "^"),
                 [src, dest] <- String.split(spec, ":", parts: 2),
                 wildcard when wildcard != nil <- match_ref_pattern(src, source) do
              String.replace(dest, "*", wildcard) == @remotes <> branch
            else
              _ -> false
            end
          end)

        not excluded and not mapped

      {:error, %{exit_code: -1} = error} ->
        throw({:git_error, error})

      {:error, _} ->
        true
    end
  end

  defp match_ref_pattern(pattern, ref) do
    case String.split(pattern, "*") do
      [^ref] ->
        ""

      [_] ->
        nil

      [prefix, suffix] ->
        if String.starts_with?(ref, prefix) and String.ends_with?(ref, suffix) and
             byte_size(ref) >= byte_size(prefix) + byte_size(suffix),
           do:
             binary_part(
               ref,
               byte_size(prefix),
               byte_size(ref) - byte_size(prefix) - byte_size(suffix)
             ),
           else: nil

      _ ->
        nil
    end
  end

  defp with_follow_tags(fun) do
    previous = Process.get(:git_cache_follow_tags, false)
    Process.put(:git_cache_follow_tags, true)

    try do
      fun.()
    after
      Process.put(:git_cache_follow_tags, previous)
    end
  end

  # _resolve_and_checkout_requested_ref(update=True, strict=False).
  defp checkout_requested_ref(repo, ref) do
    cached =
      if Regex.match?(@full_sha, ref), do: resolve_local_requested_ref(repo, ref, 10), else: nil

    commit = cached || fetch_requested_ref(repo, ref, 60)
    git!(["checkout", "--force", "--detach", commit], repo, 30)
    remember_requested_ref(repo, ref, commit)
  end

  # GitHelper.fetch_requested_ref(follow_tags=False, allow_cached=True).
  defp fetch_requested_ref(repo, ref, timeout) do
    {candidates, object_id?} = validate_requested_ref(repo, ref, timeout)

    from_remote =
      if candidates != [] do
        case catch_git(fn -> select_remote_ref(repo, candidates, timeout) end) do
          {:error, %{exit_code: 2} = error} ->
            if object_id?, do: nil, else: throw({:git_error, error})

          {:error, error} ->
            case resolve_local_requested_ref(repo, ref, timeout) do
              nil -> throw({:git_error, error})
              commit -> cached_fallback(ref, error, commit)
            end

          {:ok, selected} ->
            fetch_selected(repo, selected, timeout, ref)
        end
      end

    cond do
      from_remote != nil ->
        from_remote

      object_id? ->
        case catch_git(fn -> fetch_object_id(repo, ref, timeout) end) do
          {:ok, commit} ->
            commit

          {:error, error} ->
            case try_resolve_object_id(repo, ref, timeout) do
              nil -> throw({:git_error, error})
              commit -> cached_fallback(ref, error, commit)
            end
        end

      true ->
        throw({:git_error, git_error("Git remote did not return the requested ref", 2)})
    end
  end

  defp fetch_selected(repo, {source, cached, _pinned} = selected, timeout, ref) do
    follow_tags = Process.get(:git_cache_follow_tags, false)

    command =
      ["fetch"] ++
        if(follow_tags, do: [], else: ["--no-tags"]) ++
        if(shallow?(repo, timeout), do: ["--depth", "1"], else: [])

    refspec =
      if follow_tags and cached != nil do
        if symbolic_ref?(repo, cached, timeout), do: delete_cached_ref(repo, cached, timeout)
        "+#{source}:#{cached}"
      else
        source
      end

    case catch_git(fn -> git!(command ++ ["origin", refspec], repo, timeout, true) end) do
      {:ok, _} ->
        commit =
          case catch_git(fn ->
                 {resolve_commit(repo, "FETCH_HEAD", timeout),
                  resolve_object(repo, "FETCH_HEAD", timeout)}
               end) do
            {:ok, {commit, object_id}} ->
              if cached, do: git!(["update-ref", "--no-deref", cached, object_id], repo, timeout)
              commit

            {:error, _} ->
              if cached, do: delete_cached_ref(repo, cached, timeout)
              throw({:git_error, git_error("Remote ref did not resolve to a commit", 2)})
          end

        commit

      {:error, fetch_error} ->
        case catch_git(fn -> select_remote_ref(repo, [selected], timeout) end) do
          {:error, %{exit_code: 2} = probe} -> throw({:git_error, probe})
          _ -> :ok
        end

        case cached && try_resolve_cached_ref(repo, cached, timeout) do
          commit when is_binary(commit) -> cached_fallback(ref, fetch_error, commit)
          _ -> throw({:git_error, fetch_error})
        end
    end
  end

  defp cached_fallback(ref, error, commit) do
    # allow_cached=not strict
    if Process.get(:git_cache_strict), do: throw({:git_error, error})

    Logger.warning(
      "Could not refresh requested ref #{redact(ref)}: #{error.message}. Using the matching cached ref."
    )

    commit
  end

  # _requested_ref_candidates: {source, cached, pinned} per candidate.
  defp candidates(ref) do
    cond do
      Regex.match?(@full_sha, ref) ->
        {[], true}

      String.starts_with?(ref, @heads) ->
        {[{ref, @remotes <> String.replace_prefix(ref, @heads, ""), false}], false}

      String.starts_with?(ref, @tags) ->
        {[{ref, ref, true}], false}

      String.starts_with?(ref, @remotes) ->
        {[{@heads <> String.replace_prefix(ref, @remotes, ""), ref, false}], false}

      String.starts_with?(ref, "origin/") ->
        branch = String.replace_prefix(ref, "origin/", "")
        {[{@heads <> branch, @remotes <> branch, false}], false}

      String.starts_with?(ref, "refs/") ->
        {[{ref, nil, false}], false}

      true ->
        {[{@heads <> ref, @remotes <> ref, false}, {@tags <> ref, @tags <> ref, true}],
         Regex.match?(@short_sha, ref)}
    end
  end

  defp validate_requested_ref(repo, ref, timeout) do
    if ref in @symbolic,
      do: throw({:git_error, git_error("Symbolic default refs are not supported", 1)})

    {cands, object_id?} = candidates(ref)

    unless Regex.match?(@full_sha, ref) do
      command =
        cond do
          String.starts_with?(ref, "refs/") ->
            [{source, _, _}] = cands
            ["check-ref-format", source]

          String.starts_with?(ref, "origin/") ->
            ["check-ref-format", "--branch", String.replace_prefix(ref, "origin/", "")]

          true ->
            ["check-ref-format", "--branch", ref]
        end

      git!(command, repo, timeout, true)
    end

    {cands, object_id?}
  end

  defp resolve_local_requested_ref(repo, ref, timeout) do
    {cands, object_id?} = validate_requested_ref(repo, ref, timeout)

    Enum.find_value(cands, fn {_, cached, _} ->
      cached && try_resolve_cached_ref(repo, cached, timeout)
    end) ||
      if(object_id?, do: try_resolve_object_id(repo, ref, timeout))
  end

  @doc """
  `is_skills_repo_pinned(repo_path, ref)`: whether `ref` names a cached tag
  or an object ID (false when it cannot be classified).
  """
  def pinned?(repo, ref) do
    case catch_git(fn ->
           {cands, object_id?} = validate_requested_ref(repo, ref, 10)

           case Enum.find(cands, fn {_, cached, _} ->
                  cached && try_resolve_cached_ref(repo, cached, 10)
                end) do
             {_, _, pinned} -> pinned
             nil -> object_id? and try_resolve_object_id(repo, ref, 10) != nil
           end
         end) do
      {:ok, pinned} -> pinned
      {:error, _} -> false
    end
  end

  defp remember_requested_ref(repo, ref, commit) do
    {cands, _} = validate_requested_ref(repo, ref, 10)

    branch =
      Enum.find(cands, fn {source, cached, _} ->
        String.starts_with?(source, @heads) and cached != nil and
          try_resolve_cached_ref(repo, cached, 10) == commit
      end)

    case branch do
      {source, _, _} -> git!(["config", "--local", @requested_branch, source], repo, 10)
      nil -> clear_requested_branch(repo)
    end
  end

  defp clear_requested_branch(repo) do
    case catch_git(fn -> git!(["config", "--get", @requested_branch], repo, 10, true) end) do
      {:ok, _} -> git!(["config", "--local", "--unset-all", @requested_branch], repo, 10)
      {:error, %{exit_code: 1}} -> :ok
      {:error, error} -> throw({:git_error, error})
    end
  end

  defp select_remote_ref(repo, cands, timeout) do
    sources = Enum.map(cands, &elem(&1, 0))

    output =
      case catch_git(fn ->
             git!(["ls-remote", "--exit-code", "--refs", "origin" | sources], repo, timeout, true)
           end) do
        {:ok, output} ->
          output

        {:error, %{exit_code: 2} = error} ->
          for {_, cached, _} <- cands, cached != nil, do: delete_cached_ref(repo, cached, timeout)
          throw({:git_error, error})

        {:error, error} ->
          throw({:git_error, error})
      end

    available =
      output
      |> String.split("\n")
      |> Enum.flat_map(fn line ->
        case String.split(line, "\t", parts: 2) do
          [_, name] -> [name]
          _ -> []
        end
      end)

    for {source, cached, _} <- cands,
        cached != nil,
        source not in available,
        do: delete_cached_ref(repo, cached, timeout)

    case Enum.find(cands, fn {source, _, _} -> source in available end) do
      nil -> throw({:git_error, git_error("Git remote did not return the requested ref", 2)})
      selected -> selected
    end
  end

  defp fetch_object_id(repo, ref, timeout) do
    command =
      ["fetch", "--no-tags"] ++ if(shallow?(repo, timeout), do: ["--depth", "1"], else: [])

    case catch_git(fn -> git!(command ++ ["origin", ref], repo, timeout, true) end) do
      {:ok, _} ->
        resolved = resolve_commit(repo, "FETCH_HEAD", timeout)

        if String.starts_with?(String.downcase(resolved), String.downcase(ref)),
          do: resolved,
          else:
            throw({:git_error, git_error("Fetched object does not match the requested ID", 1)})

      {:error, %{exit_code: -1} = error} ->
        throw({:git_error, error})

      {:error, _} ->
        git!(["fetch", "origin"], repo, timeout)

        resolved =
          try_resolve_object_id(repo, ref, timeout) ||
            (
              unshallow = if shallow?(repo, timeout), do: ["--unshallow"], else: []

              git!(
                ["fetch"] ++
                  unshallow ++ ["origin", "+#{@heads}*:#{@remotes}*", "+#{@tags}*:#{@tags}*"],
                repo,
                timeout,
                true
              )

              try_resolve_object_id(repo, ref, timeout)
            )

        resolved ||
          throw({:git_error, git_error("Fetched object does not match the requested ID", 1)})
    end
  end

  defp resolve_commit(repo, ref, timeout),
    do:
      git!(["rev-parse", "--verify", "--end-of-options", ref <> "^{commit}"], repo, timeout, true)

  defp resolve_object(repo, ref, timeout),
    do: git!(["rev-parse", "--verify", "--end-of-options", ref], repo, timeout, true)

  defp try_resolve_commit(repo, ref, timeout) do
    case catch_git(fn -> resolve_commit(repo, ref, timeout) end) do
      {:ok, commit} -> commit
      {:error, %{exit_code: -1} = error} -> throw({:git_error, error})
      {:error, _} -> nil
    end
  end

  defp try_resolve_cached_ref(repo, ref, timeout) do
    if symbolic_ref?(repo, ref, timeout), do: nil, else: try_resolve_commit(repo, ref, timeout)
  end

  defp symbolic_ref?(repo, ref, timeout) do
    case catch_git(fn -> git!(["symbolic-ref", "-q", ref], repo, timeout, true) end) do
      {:ok, _} -> true
      {:error, %{exit_code: 1}} -> false
      {:error, error} -> throw({:git_error, error})
    end
  end

  defp try_resolve_object_id(repo, ref, timeout) do
    case try_resolve_commit(repo, ref, timeout) do
      nil -> nil
      commit -> if String.starts_with?(String.downcase(commit), String.downcase(ref)), do: commit
    end
  end

  defp shallow?(repo, timeout),
    do: git!(["rev-parse", "--is-shallow-repository"], repo, timeout) == "true"

  defp delete_cached_ref(repo, ref, timeout),
    do: git!(["update-ref", "--no-deref", "-d", ref], repo, timeout)

  ## Running git

  defp catch_git(fun) do
    {:ok, fun.()}
  catch
    {:git_error, error} -> {:error, error}
  end

  defp git_error(message, code), do: %{message: message, exit_code: code, stderr: ""}

  @doc """
  `run_git_command(["git" | args], cwd, timeout)`: stdout stripped, or a
  thrown `{:git_error, %{message, exit_code, stderr}}` (exit code -1 for a
  timeout, after which the process is killed, as `subprocess.run` does).
  """
  def git!(args, cwd, timeout, _expected_failure \\ false),
    do: args |> run(cwd, timeout) |> py_strip()

  @doc "`git <args>` with the stdout as it is (`subprocess.run` with no cwd)."
  def git_raw!(args, timeout), do: run(args, nil, timeout)

  defp run(args, cwd, timeout) do
    err = Path.join(System.tmp_dir!(), "actor-box-git-#{System.unique_integer([:positive])}.err")
    git = System.find_executable("git") || "git"
    timeout_bin = System.find_executable("timeout")

    # `timeout -s KILL` kills git when the time runs out, as subprocess.run
    # does; stderr goes to a file so stdout stays git's alone.
    argv =
      if timeout_bin,
        do: ["-c", @with_timeout, timeout_bin, "#{timeout}", git | args],
        else: ["-c", "exec \"$0\" \"$@\" 2>\"$GIT_ERR_FILE\"", git | args]

    opts = [env: [{"GIT_ERR_FILE", err}]] ++ if(cwd, do: [cd: cwd], else: [])

    try do
      {out, status} = System.cmd("/bin/sh", argv, opts)

      stderr =
        case File.read(err) do
          {:ok, text} -> text
          _ -> ""
        end

      cmd_str = Enum.join(["git" | Enum.map(args, &redact/1)], " ")

      cond do
        status == 0 ->
          out

        timeout_bin != nil and status == 137 ->
          Logger.error("Git command timed out: #{cmd_str}")

          throw(
            {:git_error,
             %{
               message: "Git command timed out: #{cmd_str}",
               exit_code: -1,
               stderr: "Command timed out"
             }}
          )

        true ->
          Logger.debug(
            "Git command failed: #{cmd_str}. Exit code: #{status}. Stderr: #{redact(stderr)}"
          )

          throw(
            {:git_error,
             %{
               message: "Git command failed: #{cmd_str}",
               exit_code: status,
               stderr: String.trim(redact(stderr))
             }}
          )
      end
    after
      File.rm(err)
    end
  end

  defp py_strip(text), do: ActorBox.Settings.Validators.py_strip(text)

  @doc false
  def redact(text), do: Regex.replace(~r{(://)[^/@\s]+@}, text, "\\1****@")
end
