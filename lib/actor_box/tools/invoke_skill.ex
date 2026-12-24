defmodule ActorBox.Tools.InvokeSkill do
  @moduledoc """
  The SDK's built-in `invoke_skill` (`openhands/sdk/tool/builtins/invoke_skill.py`,
  `InvokeSkillExecutor`): the named skill of the agent context, its content
  rendered with `render_content_with_commands` (`skills/execute.py`: inline
  `` !`cmd` `` run through the shell in the working directory, code spans and
  fences kept, `` \\!`cmd` `` literal) and the footer naming its directory.

  `run/3` answers `{observation, invoked}`: the `InvokeSkillObservation`
  dump and the name to add to the state's `invoked_skills` (nil on an error).
  """

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Skills.Paths

  @max_output 50 * 1024
  @timeout 10.0

  # fenced block (an unclosed one runs to the end), escaped command, inline
  # code not after `!`, command.
  @pattern ~r/(?P<fenced>```[\s\S]*?(?:```|$))|(?P<escaped>\\!`[^`]+`)|(?P<inline>(?<!!)`[^`]+`)|!`(?P<cmd>[^`]+)`/u

  @doc "Run an `InvokeSkillAction` dump against the context's skill dumps."
  def run(action, skills, working_dir) do
    name = action |> Object.get("name") |> py_strip()

    case Enum.find(skills, &(Object.get(&1, "name") == name)) do
      nil ->
        available =
          skills
          |> Enum.reject(&(Object.get(&1, "disable_model_invocation") == true))
          |> Enum.map(&Object.get(&1, "name"))
          |> Enum.sort()
          |> Enum.join(", ")

        available = if available == "", do: "<none>", else: available
        {error(name, "Unknown skill '#{name}'. Available skills: #{available}."), nil}

      skill ->
        if Object.get(skill, "disable_model_invocation") == true do
          {error(
             name,
             "Skill '#{name}' cannot be invoked directly. It can only be activated by trigger matching."
           ), nil}
        else
          rendered = render_content_with_commands(Object.get(skill, "content"), working_dir)
          rendered = footer(rendered, Object.get(skill, "source"), working_dir)
          {observation(rendered, false, name), name}
        end
    end
  end

  defp error(name, text), do: observation(text, true, name)

  defp observation(text, is_error, name) do
    PyJSON.object(
      content: [PyJSON.object(cache_prompt: false, type: "text", text: text)],
      is_error: is_error,
      skill_name: name,
      kind: "InvokeSkillObservation"
    )
  end

  @doc "`render_content_with_commands(content, working_dir)`."
  def render_content_with_commands(content, working_dir) do
    Regex.replace(@pattern, content, fn whole, fenced, escaped, inline, cmd ->
      cond do
        fenced != "" or inline != "" -> whole
        escaped != "" -> String.slice(escaped, 1..-1//1)
        true -> execute(cmd, working_dir)
      end
    end)
  end

  # _execute_inline_command: `sh -c` in the working directory, 10 s.
  defp execute(command, working_dir) do
    err = Path.join(System.tmp_dir!(), "actor-box-skill-#{System.unique_integer([:positive])}")

    options =
      [
        :binary,
        :exit_status,
        :stream,
        args: ["-c", "exec 2>\"$1\"; exec /bin/sh -c \"$2\"", "sh", err, command]
      ] ++ if(working_dir, do: [cd: working_dir], else: [])

    port = Port.open({:spawn_executable, "/bin/sh"}, options)
    deadline = System.monotonic_time(:millisecond) + trunc(@timeout * 1000)

    result =
      try do
        await(port, deadline)
      after
        stderr = File.read(err)
        File.rm(err)
        Process.put(:skill_stderr, stderr)
      end

    stderr =
      case Process.delete(:skill_stderr) do
        {:ok, text} -> universal_newlines(text)
        _ -> ""
      end

    case result do
      :timeout ->
        "[Error: Command `#{command}` timed out after #{@timeout}s]"

      {0, out} ->
        output = out |> universal_newlines() |> py_strip()

        if byte_size(output) > @max_output do
          cut = binary_part(output, 0, @max_output)
          valid_prefix(cut) <> "\n... [output truncated]"
        else
          output
        end

      {code, _out} ->
        "[Error: Command `#{command}` exited with code #{code}: #{stderr}]"
    end
  end

  @doc """
  The command's `{exit_code, stdout}` (or `:timeout`) from its port. A
  command that has already exited has no OS pid left (`Port.info/2` is
  nil): its output and exit status are still waiting in the mailbox.
  """
  def await(port, deadline) do
    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        nil -> nil
      end

    collect(port, [], deadline, os_pid)
  end

  defp collect(port, acc, deadline, os_pid) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} -> collect(port, [acc, data], deadline, os_pid)
      {^port, {:exit_status, code}} -> {code, IO.iodata_to_binary(acc)}
    after
      left ->
        if os_pid,
          do: System.cmd("kill", ["-9", Integer.to_string(os_pid)], stderr_to_stdout: true)

        receive do
          {^port, {:exit_status, _}} -> :ok
        after
          1000 -> Port.close(port)
        end

        :timeout
    end
  end

  # `text=True`: universal newlines.
  defp universal_newlines(text),
    do: text |> String.replace("\r\n", "\n") |> String.replace("\r", "\n")

  # `.decode("utf-8", errors="ignore")` of a cut: an incomplete last
  # character dropped.
  defp valid_prefix(bytes) do
    case :unicode.characters_to_binary(bytes) do
      text when is_binary(text) -> text
      {_, valid, _rest} -> valid
    end
  end

  # _append_skill_location_footer.
  defp footer(rendered, source, working_dir) when is_binary(source) and source != "" do
    path = source |> Path.expand() |> Paths.resolve()

    if File.regular?(path) do
      dir = Path.dirname(path)

      display =
        if working_dir && Paths.relative?(dir, Paths.resolve(working_dir)),
          do: Paths.relative_to(dir, Paths.resolve(working_dir)),
          else: dir

      rendered <>
        "\n\n---\nThis skill is located at `#{display}`. Any files it references (e.g. under `scripts/`, `references/`, `assets/`) are relative to that directory."
    else
      rendered
    end
  end

  defp footer(rendered, _source, _working_dir), do: rendered

  defp py_strip(text), do: ActorBox.Skills.Frontmatter.py_strip(text)
end
