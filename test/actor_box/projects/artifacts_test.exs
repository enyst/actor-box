defmodule ActorBox.Projects.ArtifactsTest do
  # Sets OH_PERSISTENCE_DIR for the store.
  use ExUnit.Case, async: false

  alias ActorBox.Projects.Artifacts

  @moduletag :tmp_dir
  @hex "facade01000040008000000000000001"

  setup %{tmp_dir: dir} do
    previous = System.get_env("OH_PERSISTENCE_DIR")
    System.put_env("OH_PERSISTENCE_DIR", dir)

    on_exit(fn ->
      if previous,
        do: System.put_env("OH_PERSISTENCE_DIR", previous),
        else: System.delete_env("OH_PERSISTENCE_DIR")
    end)

    source = Path.join(dir, "upload")
    File.write!(source, "v1\n")
    {:ok, _} = Artifacts.save(@hex, "notes.md", source, source: "user", base_version: nil)
    %{root: Path.join([dir, "projects", @hex, "artifacts"])}
  end

  test "a delete whose unlink fails raises and keeps the bytes", %{root: root} do
    # The record's path made a non-empty folder: its unlink fails (EISDIR),
    # as Python's meta.unlink() raises.
    meta = Path.join([root, ".meta", "notes.md.json"])
    File.rm!(meta)
    File.mkdir_p!(Path.join(meta, "inside"))

    assert_raise File.Error, fn -> Artifacts.delete(@hex, "notes.md") end
    assert File.read!(Path.join(root, "notes.md")) == "v1\n"
    assert File.read!(Path.join([root, ".versions", "notes.md", "1"])) == "v1\n"
  end

  test "a delete of files already gone is fine", %{root: root} do
    File.rm!(Path.join(root, "notes.md"))
    assert Artifacts.delete(@hex, "notes.md") == true
    assert Artifacts.delete(@hex, "notes.md") == false
  end
end
