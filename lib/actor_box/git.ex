defmodule ActorBox.Git do
  @moduledoc """
  The SDK's display git API (`openhands/sdk/git`): what changed in a
  workspace (`get_git_changes`), one file's two sides (`get_git_diff`), the
  branch's recent commits (`get_git_commits`) and what one commit changed
  (`get_commit_changes`, `get_commit_file_diff`).

  Git runs as a subprocess with its output read as Python's
  `subprocess.run(text=True, errors="replace")` reads it: invalid UTF-8
  replaced, `\\r\\n` and `\\r` turned into `\\n`. Failures are
  `{:repository, message}` (`GitRepositoryError`), `{:command, message}`
  (`GitCommandError`) or `{:path, message}` (`GitPathError`).
  """

  alias ActorBox.Files.Policy

  @empty_tree "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
  @max_diff_size 1024 * 1024
  @log_format "%H%x1f%h%x1f%an%x1f%aI%x1f%s"
  @timeout 30_000

  ## Running git

  # run_git_command: the output, stripped unless `strip: false`.
  defp git(args, cwd, opts \\ []) do
    case run(args, cwd) do
      {:ok, out, 0} ->
        {:ok, if(Keyword.get(opts, :strip, true), do: py_strip(out), else: out)}

      {:ok, _out, _status} ->
        {:error, {:command, "Git command failed: " <> shell_join(["git" | args])}}

      {:error, :timeout} ->
        {:error, {:command, "Git command timed out: " <> shell_join(["git" | args])}}

      {:error, :enoent} ->
        {:error, {:command, "Git command not found. Is git installed?"}}
    end
  end

  defp run(args, cwd) do
    case System.find_executable("git") do
      nil ->
        {:error, :enoent}

      exe ->
        task =
          Task.async(fn ->
            System.cmd(exe, args, cd: cwd, stderr_to_stdout: false, env: [])
          end)

        case Task.yield(task, @timeout) || Task.shutdown(task, :brutal_kill) do
          {:ok, {out, status}} -> {:ok, text(out), status}
          _ -> {:error, :timeout}
        end
    end
  rescue
    _ in [File.Error, ErlangError] -> {:error, :enoent}
  end

  # text=True, errors="replace": universal newlines.
  defp text(bytes) do
    bytes
    |> String.replace_invalid()
    |> String.replace("\r\n", "\n")
    |> String.replace("\r", "\n")
  end

  defp shell_join(args), do: Enum.map_join(args, " ", &shell_quote/1)

  defp shell_quote(""), do: "''"

  defp shell_quote(arg) do
    if Regex.match?(~r/[^\w@%+=:,.\/-]/u, arg),
      do: "'" <> String.replace(arg, "'", "'\"'\"'") <> "'",
      else: arg
  end

  defp probe(args, cwd) do
    case git(args, cwd) do
      {:ok, ""} -> nil
      {:ok, out} -> out
      {:error, _} -> nil
    end
  end

  ## Repository and base

  # validate_git_repository: the resolved directory.
  defp validate(dir) do
    path = Policy.resolve(dir)

    cond do
      not File.exists?(path) ->
        {:error, {:repository, "Directory does not exist: #{path}"}}

      not File.dir?(path) ->
        {:error, {:repository, "Path is not a directory: #{path}"}}

      true ->
        case git(["rev-parse", "--git-dir"], path) do
          {:ok, _} -> {:ok, path}
          {:error, _} -> {:error, {:repository, "Not a git repository: #{path}"}}
        end
    end
  end

  defp rev_parse(repo, ref), do: probe(["--no-pager", "rev-parse", "--verify", ref], repo)

  defp merge_base(repo, a, b), do: probe(["--no-pager", "merge-base", a, b], repo)

  defp current_branch(repo) do
    case probe(["--no-pager", "rev-parse", "--abbrev-ref", "HEAD"], repo) do
      "HEAD" -> nil
      branch -> branch
    end
  end

  defp has_commits?(repo) do
    case git(["--no-pager", "rev-list", "--count", "--all"], repo) do
      {:ok, count} -> py_strip(count) != "0"
      {:error, _} -> false
    end
  end

  # origin/HEAD first (no network), then `git remote show origin`.
  defp remote_default_branch(repo) do
    case probe(["--no-pager", "rev-parse", "--abbrev-ref", "origin/HEAD"], repo) do
      "origin/" <> branch when branch != "" ->
        branch

      _ ->
        with {:ok, info} <- git(["--no-pager", "remote", "show", "origin"], repo),
             line when line != nil <-
               Enum.find(String.split(info, "\n"), &String.contains?(&1, "HEAD branch:")),
             branch = line |> String.split(":") |> List.last() |> py_strip(),
             true <- branch not in ["", "(unknown)"] do
          branch
        else
          _ -> nil
        end
    end
  end

  defp tracked_changes?(repo) do
    case git(["--no-pager", "status", "--porcelain", "--untracked-files=no"], repo) do
      {:ok, status} -> py_strip(status) != ""
      {:error, _} -> true
    end
  end

  # get_valid_ref(purpose="display").
  defp valid_ref(repo, override) when is_binary(override) do
    case git(["--no-pager", "rev-parse", "--verify", override <> "^{commit}"], repo) do
      {:ok, sha} -> {:ok, sha}
      {:error, _} when override == "HEAD" -> {:ok, @empty_tree}
      error -> error
    end
  end

  defp valid_ref(repo, nil) do
    if has_commits?(repo), do: {:ok, display_base(repo)}, else: {:ok, @empty_tree}
  end

  # _get_display_base_ref.
  defp display_base(repo) do
    head = rev_parse(repo, "HEAD")
    branch = current_branch(repo)

    upstream =
      with b when b != nil <- branch,
           sha when sha != nil <- rev_parse(repo, "origin/#{b}"),
           false <- sha == head and not tracked_changes?(repo),
           do: sha,
           else: (_ -> nil)

    upstream || remote_base(repo, branch) || head || @empty_tree
  end

  defp remote_base(repo, branch) do
    case remote_default_branch(repo) do
      nil ->
        Enum.find_value(["main", "master"], :none, fn local ->
          case rev_parse(repo, local) do
            nil ->
              nil

            sha when local != branch ->
              if merge_base(repo, "HEAD", local) == sha, do: {:found, sha}, else: :stop

            _ ->
              :stop
          end
        end)
        |> case do
          {:found, sha} -> sha
          _ -> nil
        end

      default ->
        merge_base(repo, "HEAD", "origin/#{default}") || rev_parse(repo, "origin/#{default}")
    end
  end

  ## Changes

  @doc "`get_git_changes`: `{:ok, [{status, path}]}`, sorted by path."
  def changes(cwd, ref) do
    nested =
      case File.ls(cwd) do
        {:ok, names} ->
          for name <- names,
              not String.starts_with?(name, "."),
              File.dir?(Path.join(cwd, name)),
              File.exists?(Path.join([cwd, name, ".git"])),
              do: name

        {:error, _} ->
          []
      end

    {base, base_error} =
      case repo_changes(cwd, ref) do
        {:ok, changes} -> {changes, nil}
        {:error, {:repository, _} = e} when nested != [] -> {[], e}
        {:error, e} -> {nil, e}
      end

    if base == nil do
      {:error, base_error}
    else
      base = Enum.reject(base, fn {_, path} -> Enum.any?(nested, &relative_to?(path, &1)) end)

      {nested_changes, found} =
        Enum.reduce(nested, {[], false}, fn dir, {acc, found} ->
          case repo_changes(Path.join(cwd, dir), ref) do
            {:ok, changes} -> {acc ++ Enum.map(changes, fn {s, p} -> {s, join(dir, p)} end), true}
            {:error, _} -> {acc, found}
          end
        end)

      if base_error != nil and not found,
        do: {:error, base_error},
        else: {:ok, Enum.sort_by(base ++ nested_changes, &elem(&1, 1))}
    end
  end

  defp relative_to?(path, dir), do: path == dir or String.starts_with?(path, dir <> "/")

  defp join(dir, path), do: Path.join(dir, path)

  # get_changes_in_repo.
  defp repo_changes(dir, ref) do
    with {:ok, repo} <- validate(dir),
         {:ok, ref} <- valid_ref(repo, ref),
         {:ok, out} <-
           git(
             ["--no-pager", "diff", "--name-status", "-z", "--relative", ref],
             repo,
             strip: false
           ),
         {:ok, changes} <- name_status(out) do
      untracked =
        case git(
               ["--no-pager", "ls-files", "-z", "--others", "--exclude-standard"],
               repo,
               strip: false
             ) do
          {:ok, out} -> for p <- String.split(out, <<0>>), p != "", do: {"ADDED", pure(p)}
          {:error, _} -> []
        end

      {:ok, changes ++ untracked}
    end
  end

  # _parse_name_status: renames as DELETED + ADDED, copies as ADDED.
  defp name_status(output) do
    fields = String.split(output, <<0>>)
    fields = if List.last(fields) == "", do: Enum.drop(fields, -1), else: fields
    parse_fields(fields, output, [])
  end

  defp parse_fields([], _output, acc), do: {:ok, Enum.reverse(acc)}

  defp parse_fields([status | rest], output, acc) do
    count = if String.first(status) in ["R", "C"], do: 2, else: 1
    {paths, rest} = Enum.split(rest, count)

    cond do
      status == "" or length(paths) != count or Enum.any?(paths, &(&1 == "")) ->
        {:error,
         {:command,
          "Unexpected git diff output format: #{ActorBox.Settings.Validators.py_repr(output)}"}}

      String.starts_with?(status, "R") ->
        [old, new] = paths
        parse_fields(rest, output, [{"ADDED", pure(new)}, {"DELETED", pure(old)} | acc])

      String.starts_with?(status, "C") ->
        parse_fields(rest, output, [{"ADDED", pure(Enum.at(paths, 1))} | acc])

      status in ~w(M A D U T) ->
        kind =
          if status == "A", do: "ADDED", else: if(status == "D", do: "DELETED", else: "UPDATED")

        parse_fields(rest, output, [{kind, pure(hd(paths))} | acc])

      true ->
        {:error, {:command, "Unexpected git status: #{status}"}}
    end
  end

  # Path(p), as its posix string.
  defp pure(path), do: Policy.pure(path)

  ## Diffs

  @doc "`get_git_diff`: `{:ok, {modified, original}}`."
  def diff(file_path, ref) do
    path = absolute(file_path)
    missing = {:path, "File does not exist: #{path}"}
    deleted = not File.exists?(path)

    size =
      if deleted,
        do: {:ok, 0},
        else:
          (case File.stat(path) do
             {:ok, stat} -> {:ok, stat.size}
             {:error, _} -> :error
           end)

    with {:size, {:ok, size}} <- {:size, size},
         :ok <- size_ok(size),
         {:repo, repo} when repo != nil <- {:repo, closest_repo(path)},
         {:ok, repo} <- validate(repo),
         {:ok, rev} <- valid_ref(repo, ref),
         {:rel, rel} when rel != nil <- {:rel, relative(path, repo)},
         :ok <- deleted_ok(deleted, repo, rev, rel, missing) do
      original =
        case git(["show", "#{rev}:#{rel}"], repo, strip: false) do
          {:ok, text} -> normalize(text)
          {:error, _} -> ""
        end

      if deleted do
        {:ok, {"", original}}
      else
        modified =
          case File.read(path) do
            {:ok, bytes} ->
              if String.valid?(bytes),
                do: normalize(String.replace(bytes, "\r\n", "\n") |> String.replace("\r", "\n")),
                else: ""

            {:error, _} ->
              ""
          end

        {:ok, {modified, original}}
      end
    else
      {:size, :error} -> {:error, {:path, "Cannot access file: #{path}"}}
      {:repo, nil} when deleted -> {:error, missing}
      {:repo, nil} -> {:error, {:repository, "File is not in a git repository: #{path}"}}
      {:rel, nil} -> {:error, {:path, "File is not within git repository: #{path}"}}
      {:error, _} = error -> error
    end
  end

  defp size_ok(size) when size > @max_diff_size,
    do:
      {:error,
       {:path, "File too large for git diff: #{size} bytes (max: #{@max_diff_size} bytes)"}}

  defp size_ok(_), do: :ok

  defp deleted_ok(false, _repo, _rev, _rel, _missing), do: :ok

  defp deleted_ok(true, repo, rev, rel, missing) do
    spec = "#{rev}:#{rel}"

    with {:ok, "blob"} <- git(["cat-file", "-t", spec], repo),
         {:ok, size} <- git(["cat-file", "-s", spec], repo),
         {n, ""} <- Integer.parse(size) do
      size_ok(n)
    else
      _ -> {:error, missing}
    end
  end

  # Path(os.getcwd(), p).resolve().
  defp absolute(path) do
    if Policy.absolute?(path),
      do: Policy.resolve(path),
      else: Policy.resolve(Path.join(File.cwd!(), path))
  end

  # get_closest_git_repo: the nearest folder holding `.git` (a folder or
  # a file), the path itself first.
  defp closest_repo(path) do
    cond do
      File.exists?(Path.join(path, ".git")) -> path
      Path.dirname(path) == path -> nil
      true -> closest_repo(Path.dirname(path))
    end
  end

  defp relative(path, repo) do
    cond do
      path == repo ->
        "."

      String.starts_with?(path, String.trim_trailing(repo, "/") <> "/") ->
        String.replace_prefix(path, String.trim_trailing(repo, "/") <> "/", "")

      true ->
        nil
    end
  end

  # "\n".join(text.splitlines()).
  defp normalize(text), do: text |> py_splitlines() |> Enum.join("\n")

  @line_breaks [
    "\r\n",
    "\n",
    "\r",
    "\v",
    "\f",
    "\x1c",
    "\x1d",
    "\x1e",
    "\u0085",
    "\u2028",
    "\u2029"
  ]

  defp py_splitlines(""), do: []

  defp py_splitlines(text) do
    parts = String.split(text, @line_breaks)
    if List.last(parts) == "", do: Enum.drop(parts, -1), else: parts
  end

  ## Commits

  @doc "`get_git_commits`: `{:ok, {commits, has_more}}`."
  def commits(path, limit) do
    with {:ok, repo} <- validate(path) do
      case rev_parse(repo, "HEAD") do
        nil ->
          {:ok, {[], false}}

        head ->
          with {:ok, out} <-
                 git(
                   [
                     "--no-pager",
                     "log",
                     "--no-show-signature",
                     "--format=#{@log_format}",
                     "-n",
                     Integer.to_string(limit + 1),
                     head
                   ],
                   repo
                 ) do
            commits =
              for line <- py_splitlines(out),
                  [sha, short, author, ts, subject] <- [String.split(line, "\x1f")],
                  do: %{
                    sha: sha,
                    short_sha: short,
                    subject: subject,
                    author: author,
                    timestamp: ts
                  }

            {:ok, {Enum.take(commits, limit), length(commits) > limit}}
          end
      end
    end
  end

  @doc "`get_commit_changes`: `{:ok, [{status, path}]}`."
  def commit_changes(path, commit) do
    with {:ok, repo} <- validate(path),
         {:ok, sha} <- resolve_commit(repo, commit),
         {:ok, out} <-
           git(["--no-pager", "diff", "--name-status", "-z", parent(repo, sha), sha], repo,
             strip: false
           ) do
      name_status(out)
    end
  end

  @doc "`get_commit_file_diff`: `{:ok, {modified, original}}`."
  def commit_file_diff(file_path, commit) do
    path = absolute(file_path)

    with {:repo, repo} when repo != nil <- {:repo, closest_repo(path)},
         {:ok, repo} <- validate(repo),
         {:ok, sha} <- resolve_commit(repo, commit),
         parent = parent(repo, sha),
         {:rel, rel} when rel != nil <- {:rel, relative(path, repo)},
         {:ok, original} <- show_at(repo, parent, rel),
         {:ok, modified} <- show_at(repo, sha, rel) do
      {:ok, {modified, original}}
    else
      {:repo, nil} -> {:error, {:repository, "File is not in a git repository: #{path}"}}
      {:rel, nil} -> {:error, {:path, "File is not within git repository: #{path}"}}
      {:error, _} = error -> error
    end
  end

  defp resolve_commit(repo, commit),
    do: git(["--no-pager", "rev-parse", "--verify", commit <> "^{commit}"], repo)

  defp parent(repo, sha), do: rev_parse(repo, sha <> "^") || @empty_tree

  defp show_at(repo, rev, rel) do
    spec = "#{rev}:#{rel}"

    case git(["--no-pager", "cat-file", "-s", spec], repo) do
      {:error, _} ->
        {:ok, ""}

      {:ok, size} ->
        n =
          case Integer.parse(size),
            do: (
              {n, ""} -> n
              _ -> 0
            )

        with :ok <- size_ok(n) do
          case git(["--no-pager", "show", spec], repo, strip: false) do
            {:ok, text} -> {:ok, normalize(text)}
            {:error, _} -> {:ok, ""}
          end
        end
    end
  end

  # str.strip(): whitespace as Python counts it.
  defp py_strip(s), do: ActorBox.Settings.Validators.py_strip(s)
end
