defmodule ActorBox.Tools.FileEditorTest do
  # test/fixtures/file_editor_cases.json is openhands-tools' file editor run
  # on many small cases (scripts/fixtures/gen_file_editor.py): each case's
  # files are written into a fresh root, its actions run in order on one
  # editor, and every observation (as event files dump it) and the files
  # left behind must be the same here. The root is made as long as
  # Python's, since output cut at a length depends on it.
  use ExUnit.Case, async: false

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model
  alias ActorBox.Tools.{BinaryCheck, FileEditor}

  @fixture_path "test/fixtures/file_editor_cases.json"
  @external_resource @fixture_path
  {:ok, fixture} = PyJSON.decode(File.read!(@fixture_path))
  @cases Object.get(fixture, "cases")
  @chunks Object.get(fixture, "chunks")
  @tmp ~r"(/\.[^/']+\.)[a-z0-9_]{8}(\.tmp)"

  for c <- @cases do
    @case c
    test "the file editor: #{Object.get(c, "name")}" do
      replay(@case)
    end
  end

  test "binaryornot's verdict on byte chunks" do
    for chunk <- @chunks do
      bytes = Base.decode64!(Object.get(chunk, "base64"))

      assert BinaryCheck.binary_chunk?(bytes) == Object.get(chunk, "binary"),
             "chunk #{inspect(bytes, limit: 40)}"
    end
  end

  test "paths as Python's Path writes them" do
    assert FileEditor.py_path("") == "."
    assert FileEditor.py_path("/a//b/./c/") == "/a/b/c"
    assert FileEditor.py_path("//a") == "//a"
    assert FileEditor.py_path("///a") == "/a"
    assert FileEditor.py_path("a/../b") == "a/../b"
  end

  test "truncation counts code points" do
    assert FileEditor.truncate("ééééé", 4, "N") == "ééNé"
    assert FileEditor.truncate("abc", 3, "notice") == "abc"
    assert FileEditor.truncate("abcdef", 3, "notice") == "not"
  end

  defp replay(c) do
    lock = lock_root()
    root = new_root()
    key = make_ref()

    try do
      write_files(root, Object.get(c, "files"), Object.get(c, "symlinks"))

      for {action, want} <- Enum.zip(Object.get(c, "actions"), Object.get(c, "observations")) do
        {:ok, input} = PyJSON.decode(String.replace(PyJSON.encode!(action), "{root}", root))
        {:ok, model} = Model.validate("FileEditorAction", input)
        got = FileEditor.run(Model.dump(model, :plaintext, exclude_none: true), root, key)
        {:ok, got} = PyJSON.decode(norm(PyJSON.encode!(got), root))

        assert got == want,
               "#{inspect(PyJSON.encode!(action))}\nexpected: #{String.slice(PyJSON.encode!(want), 0, 1500)}\n  actual: #{String.slice(PyJSON.encode!(got), 0, 1500)}"
      end

      want = Object.get(c, "after")
      got = snapshot(root)
      assert Enum.map(got.pairs, &elem(&1, 0)) == Object.keys(want)

      for {{name, w}, {_, g}} <- Enum.zip(want.pairs, got.pairs) do
        assert g == w, "#{name} differs"
      end
    after
      FileEditor.forget(key)
      File.rm_rf!(root)
      if lock, do: Port.close(lock)
    end
  end

  defp norm(text, root),
    do: Regex.replace(@tmp, String.replace(text, root, "{root}"), "\\1{tmp}\\2")

  # The recorder's fixed root (gen_file_editor.py ROOT), whatever TMPDIR is,
  # and the flock beside it that keeps runs on one machine apart (the
  # recorder holds it for its whole run). util-linux `flock` holds it while
  # the port is open; where there is none, as on macOS, runs are not kept
  # apart.
  @root "/tmp/actor-box-qa-fe"
  @lock "/tmp/actor-box-qa-fe.lock"

  defp lock_root do
    if flock = System.find_executable("flock") do
      port =
        Port.open({:spawn_executable, flock}, [
          :binary,
          :exit_status,
          args: [@lock, "sh", "-c", "echo locked; exec cat >/dev/null"]
        ])

      receive do
        {^port, {:data, _}} -> port
        {^port, {:exit_status, status}} -> flunk("flock #{@lock} failed (#{status})")
      end
    end
  end

  defp new_root do
    File.rm_rf!(@root)
    File.mkdir_p!(@root)
    @root
  end

  defp write_files(root, files, symlinks) do
    for {name, spec} <- files.pairs do
      path = Path.join(root, name)

      if spec == nil do
        File.mkdir_p!(path)
      else
        File.mkdir_p!(Path.dirname(path))

        data =
          cond do
            Object.has_key?(spec, "text") -> Object.get(spec, "text")
            Object.has_key?(spec, "base64") -> Base.decode64!(Object.get(spec, "base64"))
            true -> String.duplicate(Object.get(spec, "repeat"), Object.get(spec, "times"))
          end

        File.write!(path, data)

        if mode = Object.get(spec, "mode") do
          File.chmod!(path, String.to_integer(String.trim_leading(mode, "0o"), 8))
        end
      end
    end

    for {name, target} <- symlinks.pairs, do: File.ln_s!(target, Path.join(root, name))
  end

  defp snapshot(root) do
    entries =
      for path <- root |> walk() |> Enum.sort(),
          {:ok, %File.Stat{type: :regular, mode: mode}} <- [File.lstat(path)] do
        data = File.read!(path)
        mode = "0o" <> Integer.to_string(Bitwise.band(mode, 0o777), 8)

        entry =
          cond do
            byte_size(data) > 1024 * 1024 -> PyJSON.object(size: byte_size(data), mode: mode)
            String.valid?(data) -> PyJSON.object(text: data, mode: mode)
            true -> PyJSON.object(base64: Base.encode64(data), mode: mode)
          end

        {norm(path, root), entry}
      end

    %Object{pairs: entries}
  end

  # Every path under `dir`, not following links (as os.walk).
  defp walk(dir) do
    for name <- File.ls!(dir), path = Path.join(dir, name) do
      case File.lstat!(path) do
        %File.Stat{type: :directory} -> [path | walk(path)]
        _ -> [path]
      end
    end
    |> List.flatten()
  end
end
