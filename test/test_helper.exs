# Tests tagged :python run the Python server's own code; they need
# ACTOR_BOX_PYTHON (see test/actor_box/settings_test.exs).
ExUnit.start(exclude: if(System.get_env("ACTOR_BOX_PYTHON"), do: [], else: [:python]))

# Stores fall back to ~/.openhands; a test that sets no persistence
# directory of its own must not write there.
persistence = Path.join(System.tmp_dir!(), "actor-box-test-#{System.os_time()}")
File.mkdir_p!(persistence)
System.put_env("OH_PERSISTENCE_DIR", persistence)
