defmodule ActorBox.Conversations.Worktree do
  @moduledoc """
  A conversation's own Git worktree, as the Python server makes it
  (`conversation_service._plan_conversation_worktree`,
  `_create_conversation_worktree`) and removes it
  (`local_storage.remove_conversation_worktree`).

  - `plan/3`: nothing when the workspace is not in a Git repository, or
    when the start point is no commit (unless `base` is `ref`, where that
    is an error). Otherwise the worktree's place,
    `<conversation_worktree_root>/<conversation id>/<repository name>`,
    its branch (`branch_prefix` + the id) and its start point: HEAD for
    `head`, `ref` for `ref` (after a fetch of origin), else origin's
    default branch after a fetch, then a local main, master, HEAD.
  - `guidance/1`: the system-message suffix the agent gets.
  - `create/1`: an earlier worktree or folder at that place and the
    branch are removed, then `git worktree add -b`.
  - `dir_of/1` and `remove/1`: the folder under the root that holds a
    workspace's worktree, removed with its repositories' worktree records
    pruned (the branches stay).

  Every step runs under one lock (`_worktree_lock`). A git failure the
  Python server does not catch is `{:error, {:unhandled, message}}`.
  """

  alias ActorBox.Files.Policy
  alias ActorBox.Settings.Model

  require Logger

  defstruct [
    :repo_root,
    :source_workspace,
    :worktree_root,
    :workspace_dir,
    :branch,
    :base,
    :ref,
    :start_point
  ]

  @timeout 30_000
  @fetch_timeout 60_000
  @default_prefix "openhands/"

  @doc "The configured `conversation_worktree_root`, made absolute."
  def root do
    config = ActorBox.Config.current()
    Path.absname(Policy.pure(config.extra["conversation_worktree_root"] || "workspace/worktrees"))
  end

  @doc "Runs `fun` under the server's one worktree lock."
  def locked(fun), do: :global.trans({__MODULE__, self()}, fun, [node()], :infinity)

  ## Plan

  @doc """
  The plan for conversation `id` (dashed) whose workspace is `working_dir`,
  with `options` (a `ConversationWorktreeOptions` model, or nil):
  `{:ok, plan}`, `{:ok, nil}` when none is made, or `{:error, response}`.
  """
  def plan(working_dir, id, options) do
    locked(fn -> plan_locked(working_dir, id, options) end)
  end

  defp plan_locked(working_dir, id, options) do
    base = (options && Model.get(options, "base")) || "default_branch"
    ref = options && Model.get(options, "ref")
    prefix = if options, do: Model.get(options, "branch_prefix"), else: @default_prefix
    source = Policy.resolve(to_string(working_dir))

    with {:ok, _} <- repository(source),
         {:ok, top} <- git(["--no-pager", "rev-parse", "--show-toplevel"], source) do
      repo_root = Policy.resolve(top)
      start = start_point(repo_root, base, ref)
      verify = ["rev-parse", "--verify", "--quiet", start <> "^{commit}"]

      case git(verify, repo_root) do
        {:ok, _} ->
          worktree_root = Path.join([root(), id, Path.basename(repo_root)])

          {:ok,
           %__MODULE__{
             repo_root: repo_root,
             source_workspace: source,
             worktree_root: worktree_root,
             workspace_dir: below(worktree_root, Path.relative_to(source, repo_root)),
             branch: prefix <> id,
             base: base,
             ref: ref,
             start_point: start
           }}

        {:error, {1, _}} when base != "ref" ->
          {:ok, nil}

        {:error, {_, message}} ->
          {:error, {:unhandled, message}}
      end
    else
      # Not a repository (git answered): Python's fallback, no worktree.
      {:error, {status, _}} when status > 0 ->
        {:ok, nil}

      :not_a_directory ->
        {:ok, nil}

      # Git did not answer (missing, or past its deadline): Python falls
      # back too, but it is logged, not taken silently.
      {:error, {_, message}} ->
        Logger.warning("No worktree for #{source}: #{message}")
        {:ok, nil}
    end
  end

  defp below(dir, "."), do: dir
  defp below(dir, relative), do: Path.join(dir, relative)

  # validate_git_repository.
  defp repository(dir),
    do: if(File.dir?(dir), do: git(~w(rev-parse --git-dir), dir), else: :not_a_directory)

  # _worktree_start_point.
  defp start_point(_repo, "head", _ref), do: "HEAD"

  defp start_point(repo, "ref", ref) when is_binary(ref) do
    if remote?(repo), do: fetch_origin(repo)
    ref
  end

  # _get_worktree_start_point: origin's default branch after a fetch (a
  # failed fetch keeps the cached refs), then main, master, HEAD.
  defp start_point(repo, _base, _ref) do
    origin =
      if remote?(repo) do
        fetch_origin(repo)

        case git(~w(symbolic-ref refs/remotes/origin/HEAD), repo) do
          {:ok, "refs/remotes/origin/" <> branch} -> "origin/" <> branch
          _ -> nil
        end
      end

    cond do
      origin -> origin
      branch?(repo, "main") -> "main"
      branch?(repo, "master") -> "master"
      true -> "HEAD"
    end
  end

  defp remote?(repo), do: match?({:ok, _}, git(~w(remote get-url origin), repo))

  defp branch?(repo, name),
    do: match?({:ok, _}, git(["show-ref", "--verify", "--quiet", "refs/heads/" <> name], repo))

  # _fetch_origin: 60 s at most, never prompting; a failure is only a
  # warning.
  defp fetch_origin(repo) do
    case git(~w(fetch origin), repo, timeout: @fetch_timeout, env: [{"GIT_TERMINAL_PROMPT", "0"}]) do
      {:ok, _} ->
        :ok

      {:error, {_, message}} ->
        Logger.warning(
          "git fetch origin failed while choosing worktree start point for #{repo}; " <>
            "using cached refs. Error: #{message}"
        )
    end
  end

  @doc "`_build_worktree_guidance`."
  def guidance(%__MODULE__{} = plan) do
    base_ref =
      case plan.base do
        "head" -> "the original workspace's current HEAD"
        "ref" -> "`#{plan.ref}`"
        _ -> "the main/master branch"
      end

    "This conversation uses a dedicated git worktree.\n" <>
      "- Original workspace: #{plan.source_workspace}\n" <>
      "- Worktree root: #{plan.worktree_root}\n" <>
      "- Active workspace: #{plan.workspace_dir}\n" <>
      "- Branch: #{plan.branch}\n" <>
      "Do all file and git work inside this worktree. Do your work on a new, " <>
      "appropriately-named branch, based off #{base_ref}, " <>
      "and do not switch back to the original workspace."
  end

  ## Create

  @doc """
  `_create_conversation_worktree`: `{:ok, workspace_dir}` or
  `{:error, response}`.
  """
  def create(%__MODULE__{} = plan), do: locked(fn -> create_locked(plan) end)

  defp create_locked(plan) do
    repo = plan.repo_root
    File.mkdir_p!(Path.dirname(plan.worktree_root))

    # Only this conversation's entry: another container's worktrees are
    # not mounted here, and a global prune would unregister them.
    with {:ok, listed} <- git(~w(worktree list --porcelain -z), repo),
         :ok <- clear(repo, plan.worktree_root, String.split(listed, "\0")),
         {:ok, branches} <- git(["branch", "--list", plan.branch], repo),
         {:ok, _} <-
           if(branches != "", do: git(["branch", "-D", plan.branch], repo), else: {:ok, ""}),
         {:ok, _} <-
           git(["worktree", "add", "-b", plan.branch, plan.worktree_root, plan.start_point], repo) do
      File.mkdir_p!(plan.workspace_dir)
      {:ok, plan.workspace_dir}
    else
      {:error, {_, message}} -> {:error, {:unhandled, message}}
    end
  end

  defp clear(repo, worktree_root, listed) do
    cond do
      ("worktree " <> worktree_root) in listed ->
        with {:ok, _} <- git(["worktree", "remove", "--force", worktree_root], repo), do: :ok

      File.exists?(worktree_root) ->
        rmtree(worktree_root)
        :ok

      true ->
        :ok
    end
  end

  @doc """
  The worktree of a launch that was refused after `create/1`: its
  checkout and the branch made for it removed, with the conversation's
  folder under the root when nothing else is in it.
  """
  def discard(%__MODULE__{} = plan) do
    locked(fn ->
      repo = plan.repo_root

      with {:ok, listed} <- git(~w(worktree list --porcelain -z), repo),
           :ok <- clear(repo, plan.worktree_root, String.split(listed, "\0")),
           {:ok, branches} when branches != "" <- git(["branch", "--list", plan.branch], repo) do
        git(["branch", "-D", plan.branch], repo)
      end

      File.rmdir(Path.dirname(plan.worktree_root))
      :ok
    end)
  end

  ## Remove

  @doc """
  `conversation_worktree_dir`: the folder under the root holding the
  worktree of a workspace at `working_dir`, or nil (not always
  `root/<id>`: a fork shares its source's workspace).
  """
  def dir_of(working_dir) do
    root = root()

    case relative(Policy.resolve(to_string(working_dir)), Policy.resolve(root)) do
      [first | _] -> Path.join(root, first)
      _ -> nil
    end
  end

  defp relative(path, base) do
    cond do
      path == base ->
        []

      String.starts_with?(path, String.trim_trailing(base, "/") <> "/") ->
        path |> String.replace_prefix(String.trim_trailing(base, "/") <> "/", "") |> Path.split()

      true ->
        nil
    end
  end

  @doc """
  `remove_conversation_worktree`: the worktrees in `dir` removed (their
  branches stay), under the worktree lock. Whether the folder is gone.
  """
  def remove(dir), do: locked(fn -> remove_locked(dir) end)

  defp remove_locked(dir) do
    if symlink?(dir) or not File.dir?(dir) do
      true
    else
      repos = for child <- worktrees(dir), repo = common_dir(child), do: repo

      if rmtree(dir) do
        # Drops git's record of the missing worktree; the branch stays.
        Enum.each(repos, &quiet_git(&1, ~w(worktree prune)))
        true
      else
        false
      end
    end
  end

  # A worktree's .git is a file pointing at the main repository.
  defp worktrees(dir) do
    case File.ls(dir) do
      {:ok, names} ->
        for name <- Enum.sort(names),
            child = Path.join(dir, name),
            not symlink?(child),
            File.regular?(Path.join(child, ".git")),
            do: child

      _ ->
        []
    end
  end

  defp common_dir(worktree),
    do: quiet_git(worktree, ~w(rev-parse --path-format=absolute --git-common-dir))

  # local_storage._git: the repository's config is agent-writable, so no
  # fsmonitor and no optional locks, in the sanitized environment.
  defp quiet_git(cwd, args) do
    full = ["--no-optional-locks", "-c", "core.fsmonitor=false", "-C", cwd | args]

    case git(full, cwd, timeout: 60_000, env: :sanitized) do
      {:ok, out} ->
        out

      {:error, {_, message}} ->
        Logger.warning("git #{Enum.join(args, " ")} failed in #{cwd}: #{message}")
        nil
    end
  end

  defp symlink?(path), do: match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path))

  # safe_rmtree: true when the folder is gone.
  defp rmtree(path) do
    case File.rm_rf(path) do
      {:ok, _} -> not File.exists?(path)
      {:error, _, _} -> false
    end
  end

  ## Running git

  # run_git_command: `{:ok, stripped output}` or `{:error, {status,
  # GitCommandError message}}`; at the deadline the git process is killed.
  defp git(args, cwd, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @timeout)
    shown = shell_join(["git" | args])

    case run(args, cwd, timeout, environment(Keyword.get(opts, :env, []))) do
      {:ok, out, 0} -> {:ok, String.trim(out)}
      {:ok, _out, status} -> {:error, {status, "Git command failed: " <> shown}}
      {:error, :timeout} -> {:error, {-1, "Git command timed out: " <> shown}}
      {:error, _} -> {:error, {-1, "Git command not found. Is git installed?"}}
    end
  end

  defp environment(:sanitized) do
    keep = ActorBox.Tools.Terminal.Env.sanitized()

    dropped =
      for {name, _} <- System.get_env(), not Map.has_key?(keep, name), do: {~c"#{name}", false}

    dropped ++ for({name, value} <- keep, do: {~c"#{name}", ~c"#{value}"})
  end

  defp environment(pairs), do: for({k, v} <- pairs, do: {~c"#{k}", ~c"#{v}"})

  # No rescue: a failure to run git at all is not a git answer, and must
  # not read as "no repository here".
  defp run(args, cwd, timeout, env) do
    case System.find_executable("git") do
      nil ->
        {:error, :enoent}

      git ->
        # stdout only, as `capture_output` reads it; exec keeps the pid git's.
        port =
          Port.open({:spawn_executable, "/bin/sh"}, [
            :binary,
            :exit_status,
            args: ["-c", ~s(exec "$0" "$@" 2>/dev/null), git | args],
            cd: cwd,
            env: env
          ])

        collect(port, System.monotonic_time(:millisecond) + timeout, [])
    end
  end

  defp collect(port, deadline, acc) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} ->
        collect(port, deadline, [acc, data])

      {^port, {:exit_status, status}} ->
        {:ok, acc |> IO.iodata_to_binary() |> String.replace_invalid(), status}
    after
      left ->
        # The pid is read only now: a quick git may have exited, and its
        # port closed, before a read at the start.
        case Port.info(port, :os_pid) do
          {:os_pid, pid} ->
            System.cmd("kill", ["-KILL", Integer.to_string(pid)], stderr_to_stdout: true)

          nil ->
            :ok
        end

        try do
          Port.close(port)
        rescue
          _ -> :ok
        end

        {:error, :timeout}
    end
  end

  # shlex.join.
  defp shell_join(args), do: Enum.map_join(args, " ", &shell_quote/1)

  defp shell_quote(""), do: "''"

  defp shell_quote(arg) do
    if Regex.match?(~r/[^\w@%+=:,.\/-]/u, arg),
      do: "'" <> String.replace(arg, "'", "'\"'\"'") <> "'",
      else: arg
  end
end
