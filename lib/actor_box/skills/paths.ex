defmodule ActorBox.Skills.Paths do
  @moduledoc """
  The `pathlib` behavior the skill loaders depend on: `Path` normalization
  (`ActorBox.Tools.FileEditor.py_path/1`), ordering (`sorted()` of paths
  compares their `/`-separated parts, so `a/b.md` sorts before `a-c.md`),
  `relative_to`, `with_suffix("")`, `stem`, `resolve()` (symlinks resolved,
  a missing tail kept), `is_relative_to`, `iterdir()` and Python 3.13's
  `rglob()` (dotfiles included, broken symlinks listed, symlinked
  directories not descended into). Also `resolves_within` and
  `get_user_persistence_dir`.
  """

  alias ActorBox.Tools.FileEditor

  @doc "`str(Path(path))`."
  def py(path), do: FileEditor.py_path(path)

  @doc "`sorted(paths)` as Python orders `Path` objects."
  def sort(paths), do: Enum.sort_by(paths, &String.split(&1, "/"))

  @doc "`path.relative_to(base)` as a string, for `path` under `base`."
  def relative_to(path, base) do
    path = py(path)
    base = py(base)

    cond do
      path == base -> "."
      base == "/" -> String.trim_leading(path, "/")
      true -> String.replace_prefix(path, base <> "/", "")
    end
  end

  @doc "`path.is_relative_to(base)` (lexical)."
  def relative?(path, base) do
    path = py(path)
    base = py(base)
    path == base or base == "/" or String.starts_with?(path, base <> "/")
  end

  @doc "`str(path.with_suffix(\"\"))`."
  def without_suffix(path) do
    dir = Path.dirname(path)
    stem = stem(path)
    if dir == "." and not String.starts_with?(path, "./"), do: stem, else: Path.join(dir, stem)
  end

  @doc "`path.stem`: the name without its last suffix (`.md` of `a.md`, none of `.md`)."
  def stem(path) do
    name = Path.basename(path)

    case :binary.matches(name, ".") do
      [] ->
        name

      matches ->
        {i, _} = List.last(matches)
        if i > 0 and i < byte_size(name) - 1, do: binary_part(name, 0, i), else: name
    end
  end

  @doc "`str(Path(path).resolve())`: absolute, with every symlink resolved."
  def resolve(path) do
    absolute = Path.expand(path)
    ["/" | parts] = Path.split(absolute)
    resolve_parts(parts, "/", 0)
  end

  defp resolve_parts([], acc, _depth), do: acc

  defp resolve_parts([part | rest], acc, depth) do
    candidate = Path.join(acc, part)

    case :file.read_link_all(String.to_charlist(candidate)) do
      {:ok, target} when depth < 40 ->
        target = List.to_string(target)
        base = if String.starts_with?(target, "/"), do: "/", else: acc
        ["/" | target_parts] = target |> Path.expand(base) |> Path.split()
        resolved = resolve_parts(target_parts, "/", depth + 1)
        resolve_parts(rest, resolved, depth + 1)

      _ ->
        resolve_parts(rest, candidate, depth)
    end
  end

  @doc "`resolves_within(path, root)`: whether `path` resolves inside the resolved `root`."
  def resolves_within?(path, root), do: relative?(resolve(path), resolve(root))

  @doc "`sorted(dir.iterdir())`: the entries' paths, or `[]` for no directory."
  def iterdir(dir) do
    case File.ls(dir) do
      {:ok, names} -> names |> Enum.map(&Path.join(py(dir), &1)) |> sort()
      {:error, _} -> []
    end
  end

  @doc "`dir.rglob(\"*.md\")`: every entry named `*.md` (unsorted)."
  def rglob_md(dir), do: walk(py(dir), &String.ends_with?(&1, ".md"))

  @doc "The files (`is_file()`) under `dir.rglob(\"*\")`, relative to `dir`."
  def rglob_files(dir) do
    dir = py(dir)

    dir
    |> walk(fn _ -> true end)
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&relative_to(&1, dir))
  end

  defp walk(dir, match?) do
    case File.ls(dir) do
      {:ok, names} ->
        Enum.flat_map(names, fn name ->
          path = Path.join(dir, name)
          here = if match?.(name), do: [path], else: []

          case File.lstat(path) do
            {:ok, %{type: :directory}} -> here ++ walk(path, match?)
            _ -> here
          end
        end)

      {:error, _} ->
        []
    end
  end

  @doc "`Path.home()`: `$HOME`, else the user's home directory."
  def home do
    case System.get_env("HOME") do
      home when home not in [nil, ""] -> home
      _ -> System.user_home!()
    end
  end

  @doc """
  `get_user_persistence_dir()`: `OH_PERSISTENCE_DIR` (with `~` expanded, a
  relative one anchored to the working directory) or `~/.openhands`.
  """
  def persistence_dir(home \\ nil) do
    case System.get_env("OH_PERSISTENCE_DIR") do
      dir when dir not in [nil, ""] -> dir |> Path.expand() |> py()
      _ -> Path.join(home || home(), ".openhands")
    end
  end
end
