# Tests tagged :python run the Python server's own code; they need
# ACTOR_BOX_PYTHON (see test/actor_box/settings_test.exs).
ExUnit.start(exclude: if(System.get_env("ACTOR_BOX_PYTHON"), do: [], else: [:python]))
