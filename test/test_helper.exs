# Tests tagged :python run the Python server's own code; they need
# ACTOR_BOX_PYTHON (see test/actor_box/settings_test.exs).
# Tests tagged :tmux drive the terminal in tmux; they are skipped where tmux
# is not installed.
ExUnit.start(
  exclude:
    if(System.get_env("ACTOR_BOX_PYTHON"), do: [], else: [:python]) ++
      if(System.find_executable("tmux"), do: [], else: [:tmux])
)

# Stores fall back to ~/.openhands; a test that sets no persistence
# directory of its own must not write there.
persistence = Path.join(System.tmp_dir!(), "actor-box-test-#{System.os_time()}")
File.mkdir_p!(persistence)
System.put_env("OH_PERSISTENCE_DIR", persistence)

# A profile launch loads the public skills (a clone of the extensions
# repository); the recordings turn them off, and so do the replays. Tests
# of public skills point the loader at a local clone themselves.
System.put_env("OH_PUBLIC_SKILLS_ENABLED", "false")

# The terminals' tmux servers outlive the VM unless closed: stop them (and
# the per-server TMUX_TMPDIR) when the suite ends.
ExUnit.after_suite(fn _ ->
  Supervisor.terminate_child(ActorBox.Supervisor, ActorBox.Tools.Terminal.Sessions)
end)
