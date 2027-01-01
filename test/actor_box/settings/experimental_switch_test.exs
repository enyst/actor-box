defmodule ActorBox.Settings.ExperimentalSwitchTest do
  # OH_PERSISTENCE_DIR is process-wide.
  use ExUnit.Case, async: false

  alias ActorBox.Settings.Experimental

  setup do
    dir = Path.join(System.tmp_dir!(), "actor-box-switch-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    old = System.get_env("OH_PERSISTENCE_DIR")
    System.put_env("OH_PERSISTENCE_DIR", dir)

    on_exit(fn ->
      if old,
        do: System.put_env("OH_PERSISTENCE_DIR", old),
        else: System.delete_env("OH_PERSISTENCE_DIR")

      File.rm_rf!(dir)
    end)

    %{dir: dir}
  end

  test "a settings file that cannot be read is its own 409, not the feature's", %{dir: dir} do
    # Reading a directory fails with an OS error (IsADirectoryError in Python).
    File.mkdir_p!(Path.join(dir, "settings.json"))

    assert Experimental.require("ask_user", "Decision cards are turned off") ==
             {:json, 409,
              ActorBox.PyJSON.object(
                detail: "Cannot read the settings file to check the feature flag"
              )}

    refute Experimental.enabled_now?("ask_user")
  end

  test "no settings file: the feature is off" do
    assert Experimental.require("ask_user", "Decision cards are turned off") ==
             {:json, 409, ActorBox.PyJSON.object(detail: "Decision cards are turned off")}
  end
end
