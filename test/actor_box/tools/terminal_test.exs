defmodule ActorBox.Tools.TerminalTest do
  # The terminal's pieces against the SDK: the command analysis
  # (test/fixtures/terminal_bash_cases.json, recorded from tree-sitter-bash
  # by scripts/fixtures/gen_terminal_bash.py), the PS1 prompt, secret
  # masking, the LLM text and its truncation. The runs themselves are
  # replayed byte for byte in agent_run_http_test.exs.
  use ExUnit.Case, async: true

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Tools.Terminal
  alias ActorBox.Tools.Terminal.{Bash, Tmux}

  @fixture_path "test/fixtures/terminal_bash_cases.json"
  @external_resource @fixture_path
  {:ok, fixture} = PyJSON.decode(File.read!(@fixture_path))
  @ps1 Object.get(fixture, "ps1")
  @cases Object.get(fixture, "cases")

  test "the PS1 prompt is the SDK's" do
    assert Tmux.ps1() == @ps1
  end

  for {c, i} <- Enum.with_index(@cases) do
    @case c
    test "command analysis ##{i}: #{inspect(Object.get(c, "command"))}" do
      command = Object.get(@case, "command")
      assert Bash.split(command) == Object.get(@case, "split"), "split"
      assert Bash.escape_special(command) == Object.get(@case, "escaped"), "escape"
      assert Bash.heredoc_boundary?(command) == Object.get(@case, "heredoc_boundary"), "heredoc"
    end
  end

  test "the literal-argument check" do
    assert Terminal.literal_kind(~s(["ls", "-la"])) == "list literal"
    assert Terminal.literal_kind("  [{'a': 1}]") == "list literal"
    assert Terminal.literal_kind("[[1, 2]]") == "nested list literal"
    assert Terminal.literal_kind("[[ -f x ]]") == nil
    assert Terminal.literal_kind(~s({"key": 1})) == "dict literal"
    assert Terminal.literal_kind("{ ls; }") == nil
    assert Terminal.literal_kind("[") == nil
  end

  test "secret values are masked, overlapping occurrences as one" do
    secrets = [{"A", "abc"}, {"B", "bcd"}, {"C", "00"}]
    assert Terminal.mask("xabcdx", secrets) == "x<secret-hidden>x"

    assert Terminal.mask("000 abc abc", secrets) ==
             "<secret-hidden> <secret-hidden> <secret-hidden>"

    assert Terminal.mask("nothing here", secrets) == "nothing here"
    assert Terminal.mask("é abc é", [{"A", "abc"}, {"E", ""}]) == "é <secret-hidden> é"
  end

  test "the LLM text: prefix, output, suffix, directory, interpreter, exit code" do
    observation =
      PyJSON.object(
        content: [PyJSON.object(cache_prompt: false, type: "text", text: "out")],
        is_error: true,
        metadata:
          PyJSON.object(
            exit_code: 2,
            pid: -1,
            working_dir: "/w",
            py_interpreter_path: "",
            prefix: "P\n",
            suffix: "\nS"
          ),
        kind: "TerminalObservation"
      )

    assert Terminal.llm_content(observation) == [
             "[An error occurred during execution.]\n",
             "P\nout\nS\n[Current working directory: /w]\n[Command finished with exit code 2]"
           ]
  end

  @tag :tmp_dir
  test "a long LLM text is cut, the whole saved once", %{tmp_dir: dir} do
    content = Enum.map_join(1..40_000, "\n", &Integer.to_string/1)
    save = Path.join(dir, "observations")
    cut = Terminal.maybe_truncate(content, 30_000, save, "terminal")
    hash = :crypto.hash(:sha256, content) |> Base.encode16(case: :lower) |> binary_part(0, 8)
    path = Path.join(save, "terminal_output_#{hash}.txt")
    assert File.read!(path) == content
    assert String.length(cut) == 30_000
    assert cut =~ "The complete output has been saved to #{path} - you can use other tools"
    # The line the cut starts around: the lines of the head the base notice
    # leaves room for ((30000 - 113) / 2, rounded up), plus one.
    head = String.slice(content, 0, 14_944)
    lines = head |> String.split("\n") |> Enum.reject(&(&1 == "")) |> length()
    assert cut =~ "(truncated part starts around line #{lines + 1})"

    assert Terminal.maybe_truncate("short", 30_000, save, "terminal") == "short"
  end

  # As Python's TerminalExecutor answers the same calls (one pane, run in
  # order); a heredoc's output is compared without its blank lines, which
  # depend on when the boundary's echo lands.
  @tag :tmux
  @tag :tmp_dir
  @tag timeout: 60_000
  test "a pane: a command sent while one runs, Ctrl+C, a heredoc", %{tmp_dir: dir} do
    context = %{conv_dir: Path.join(dir, "conv"), working_dir: dir, secrets: []}
    File.mkdir_p!(context.conv_dir)

    run = fn action ->
      {:ok, observation} = Terminal.run(action, context)
      Terminal.dump(observation)
    end

    try do
      first = run.(%{"command" => "echo start; sleep 5", "timeout" => 1})
      assert text(first) == "start"
      assert Object.get(first, "exit_code") == -1

      assert Object.get(Object.get(first, "metadata"), "suffix") =~
               "\n[The command timed out after 1.0 seconds. You may wait longer"

      refused = run.(%{"command" => "C-d"})
      assert Object.get(refused, "is_error") == true
      metadata = Object.get(refused, "metadata")
      assert Object.get(metadata, "prefix") == "[Below is the output of the previous command.]\n"

      assert Object.get(metadata, "suffix") =~
               ~s(\n[Your command "C-d" is NOT executed. The previous command is still running)

      stopped = run.(%{"command" => "C-c", "is_input" => true})
      assert text(stopped) == "^C"
      assert Object.get(stopped, "exit_code") == 130

      assert Object.get(Object.get(stopped, "metadata"), "suffix") ==
               "\n[The command completed with exit code 130. CTRL+C was sent.]"

      heredoc =
        run.(%{
          "command" => "cat <<'EOF' > notes.txt\nfirst line\n  indented $HOME\nEOF\ncat notes.txt"
        })

      assert File.read!(Path.join(dir, "notes.txt")) == "first line\n  indented $HOME\n"
      assert Object.get(heredoc, "exit_code") == 0

      assert heredoc |> text() |> String.split("\n") |> Enum.reject(&(&1 == "")) == [
               "cat <<'EOF' > notes.txt",
               "first line",
               "  indented $HOME",
               "EOF",
               "cat notes.txt",
               "first line",
               "  indented $HOME"
             ]

      assert text(run.(%{"command" => "echo $((6*7))"})) == "42"
    after
      Terminal.close(context.conv_dir)
    end
  end

  defp text(observation),
    do: observation |> Object.get("content") |> hd() |> Object.get("text")
end
