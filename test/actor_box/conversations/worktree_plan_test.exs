defmodule ActorBox.Conversations.WorktreePlanTest do
  # `_plan_conversation_worktree`'s choice: no usable base commit, no
  # worktree (the launch shares the folder); a base commit, a worktree,
  # which actor-box refuses (501).
  use ExUnit.Case, async: true

  alias ActorBox.Conversations.Launch

  @moduletag :tmp_dir

  defp git(dir, args) do
    env = [
      {"GIT_AUTHOR_NAME", "QA"},
      {"GIT_AUTHOR_EMAIL", "qa@example.invalid"},
      {"GIT_COMMITTER_NAME", "QA"},
      {"GIT_COMMITTER_EMAIL", "qa@example.invalid"},
      {"GIT_CONFIG_GLOBAL", "/dev/null"},
      {"GIT_CONFIG_NOSYSTEM", "1"}
    ]

    {out, 0} = System.cmd("git", args, cd: dir, env: env, stderr_to_stdout: true)
    out
  end

  defp refused?(result), do: match?({:error, {:json, 501, _}}, result)

  test "a clone of an empty origin shares until the origin has a commit", %{tmp_dir: tmp} do
    origin = Path.join(tmp, "origin.git")
    File.mkdir_p!(origin)
    git(origin, ~w(init -q --bare -b main))
    git(tmp, ["clone", "-q", origin, "work"])
    work = Path.join(tmp, "work")
    # origin's default branch, as a clone of a non-empty origin (or a fetch
    # with a newer git's followRemoteHEAD) records it.
    git(work, ~w(symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main))

    assert Launch.plan_worktree(work, nil) == :ok

    # Another checkout pushes the first commit: the plan's fetch sees it.
    git(tmp, ["clone", "-q", origin, "pusher"])
    pusher = Path.join(tmp, "pusher")
    git(pusher, ~w(commit -q --allow-empty -m first))
    git(pusher, ~w(push -q origin HEAD:main))

    assert refused?(Launch.plan_worktree(work, nil))
  end

  test "an unreachable origin keeps the cached refs", %{tmp_dir: tmp} do
    work = Path.join(tmp, "work")
    File.mkdir_p!(work)
    git(work, ~w(init -q -b main))
    git(work, ["remote", "add", "origin", Path.join(tmp, "missing.git")])
    assert Launch.plan_worktree(work, nil) == :ok

    git(work, ~w(commit -q --allow-empty -m first))
    assert refused?(Launch.plan_worktree(work, nil))
  end

  test "a plan fetches origin once", %{tmp_dir: tmp} do
    origin = Path.join(tmp, "origin.git")
    File.mkdir_p!(origin)
    git(origin, ~w(init -q --bare -b main))
    git(tmp, ["clone", "-q", origin, "work"])
    work = Path.join(tmp, "work")
    git(work, ~w(symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main))

    # Each fetch from a local origin runs its upload-pack: count them.
    count = Path.join(tmp, "fetches")
    pack = Path.join(tmp, "upload-pack")
    File.write!(pack, "#!/bin/sh\necho x >> '#{count}'\nexec git-upload-pack \"$@\"\n")
    File.chmod!(pack, 0o755)
    git(work, ["config", "remote.origin.uploadpack", pack])

    assert Launch.plan_worktree(work, nil) == :ok
    assert File.read!(count) == "x\n"
  end

  test "outside a repository there is no worktree" do
    # Not the ExUnit tmp_dir: that one is inside this repository.
    dir = Path.join(System.tmp_dir!(), "actor-box-plan-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    assert Launch.plan_worktree(dir, nil) == :ok
  end
end
