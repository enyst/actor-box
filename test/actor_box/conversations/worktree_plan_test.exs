defmodule ActorBox.Conversations.WorktreePlanTest do
  # `_plan_conversation_worktree`'s choice: no usable base commit, no
  # worktree (the launch shares the folder); a base commit, a worktree.
  # Then `_create_conversation_worktree` and its removal.
  use ExUnit.Case, async: true

  alias ActorBox.Conversations.Worktree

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

  @id "0c0ffee0-0000-4000-8000-000000000001"

  defp plan(dir), do: Worktree.plan(dir, @id, nil)
  defp planned?(result), do: match?({:ok, %Worktree{}}, result)

  test "a clone of an empty origin shares until the origin has a commit", %{tmp_dir: tmp} do
    origin = Path.join(tmp, "origin.git")
    File.mkdir_p!(origin)
    git(origin, ~w(init -q --bare -b main))
    git(tmp, ["clone", "-q", origin, "work"])
    work = Path.join(tmp, "work")
    # origin's default branch, as a clone of a non-empty origin (or a fetch
    # with a newer git's followRemoteHEAD) records it.
    git(work, ~w(symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main))

    assert plan(work) == {:ok, nil}

    # Another checkout pushes the first commit: the plan's fetch sees it.
    git(tmp, ["clone", "-q", origin, "pusher"])
    pusher = Path.join(tmp, "pusher")
    git(pusher, ~w(commit -q --allow-empty -m first))
    git(pusher, ~w(push -q origin HEAD:main))

    assert planned?(plan(work))
  end

  test "an unreachable origin keeps the cached refs", %{tmp_dir: tmp} do
    work = Path.join(tmp, "work")
    File.mkdir_p!(work)
    git(work, ~w(init -q -b main))
    git(work, ["remote", "add", "origin", Path.join(tmp, "missing.git")])
    assert plan(work) == {:ok, nil}

    git(work, ~w(commit -q --allow-empty -m first))
    assert planned?(plan(work))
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

    assert plan(work) == {:ok, nil}
    assert File.read!(count) == "x\n"
  end

  test "outside a repository there is no worktree" do
    # Not the ExUnit tmp_dir: that one is inside this repository.
    dir = Path.join(System.tmp_dir!(), "actor-box-plan-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    assert plan(dir) == {:ok, nil}
  end

  test "a worktree made, replaced, and removed with its record pruned", %{tmp_dir: tmp} do
    work = Path.join(tmp, "work")
    File.mkdir_p!(Path.join(work, "sub"))
    git(work, ~w(init -q -b main))
    File.write!(Path.join(work, "sub/a.txt"), "one\n")
    git(work, ~w(add .))
    git(work, ~w(commit -q -m first))

    {:ok, planned} = Worktree.plan(Path.join(work, "sub"), @id, nil)
    assert planned.start_point == "main"
    assert planned.branch == "openhands/" <> @id
    assert planned.workspace_dir == Path.join(planned.worktree_root, "sub")

    holder = Path.join(tmp, "worktrees/" <> @id)
    planned = %{planned | worktree_root: Path.join(holder, "work")}
    planned = %{planned | workspace_dir: Path.join(planned.worktree_root, "sub")}

    assert {:ok, dir} = Worktree.create(planned)
    assert File.read!(Path.join(dir, "a.txt")) == "one\n"
    assert git(work, ~w(branch --show-current)) == "main\n"

    # Made again: the old worktree and branch give way.
    File.write!(Path.join(dir, "scratch.txt"), "x")
    assert {:ok, ^dir} = Worktree.create(planned)
    refute File.exists?(Path.join(dir, "scratch.txt"))

    assert Worktree.remove(holder)
    refute File.exists?(holder)
    refute git(work, ~w(worktree list)) =~ "worktrees"
    # The branch stays.
    assert git(work, ["branch", "--list", planned.branch]) =~ planned.branch
  end

  test "a missing ref is an error, not a shared folder", %{tmp_dir: tmp} do
    work = Path.join(tmp, "work")
    File.mkdir_p!(work)
    git(work, ~w(init -q -b main))
    git(work, ~w(commit -q --allow-empty -m first))

    {:ok, options} =
      ActorBox.Settings.Model.validate(
        "ConversationWorktreeOptions",
        ActorBox.PyJSON.object(base: "ref", ref: "nope")
      )

    assert Worktree.plan(work, @id, options) ==
             {:error,
              {:unhandled, "Git command failed: git rev-parse --verify --quiet 'nope^{commit}'"}}

    {:ok, head} =
      ActorBox.Settings.Model.validate(
        "ConversationWorktreeOptions",
        ActorBox.PyJSON.object(base: "head")
      )

    assert {:ok, %Worktree{start_point: "HEAD"}} = Worktree.plan(work, @id, head)
  end
end
