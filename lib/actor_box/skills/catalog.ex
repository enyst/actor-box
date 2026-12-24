defmodule ActorBox.Skills.Catalog do
  @moduledoc """
  Skill lists as the agent sees them (`openhands/sdk/skills/skill.py`):
  `to_prompt` (the `<available_skills>` block) and `merge_skills_by_name`.
  """

  alias ActorBox.Settings.Model
  alias ActorBox.Skills.Frontmatter
  alias ActorBox.Tools.FileEditor

  @doc """
  `to_prompt(skills, max_description_length)`: each skill's name and
  description (else the first content line that is not blank or a heading,
  counting the rest of the content as truncated), cut at the limit with a
  note pointing to `invoke_skill`, XML-escaped; no `<location>`.
  """
  def to_prompt(skills, max_description_length \\ 1024)

  def to_prompt([], _max),
    do: "<available_skills>\n  no available skills\n</available_skills>"

  def to_prompt(skills, max) do
    entries =
      Enum.flat_map(skills, fn skill ->
        name = field(skill, "name")
        {description, truncated} = description(skill)
        length = FileEditor.cp_length(description)

        {description, truncated} =
          if length > max,
            do: {FileEditor.cp_slice(description, 0, max), truncated + length - max},
            else: {description, truncated}

        description =
          if truncated > 0,
            do:
              description <>
                "... [#{truncated} characters truncated. Call invoke_skill(name=\"#{name}\") to load the full skill]",
            else: description

        [
          "  <skill>",
          "    <name>#{escape(Frontmatter.py_strip(name))}</name>",
          "    <description>#{escape(Frontmatter.py_strip(description))}</description>",
          "  </skill>"
        ]
      end)

    Enum.join(["<available_skills>" | entries] ++ ["</available_skills>"], "\n")
  end

  defp description(skill) do
    case field(skill, "description") do
      d when d not in [nil, ""] ->
        {d, 0}

      _ ->
        content = field(skill, "content")

        content
        |> String.split("\n")
        |> Enum.reduce_while(0, fn line, before ->
          stripped = Frontmatter.py_strip(line)

          if stripped == "" or String.starts_with?(stripped, "#") do
            {:cont, before + FileEditor.cp_length(line) + 1}
          else
            rest = FileEditor.cp_length(content) - (before + FileEditor.cp_length(line))
            {:halt, {stripped, max(0, rest)}}
          end
        end)
        |> case do
          {d, truncated} -> {d, truncated}
          _ -> {"", 0}
        end
    end
  end

  # A skill is a `Skill` model or its dump.
  defp field(%Model{} = skill, key), do: Model.get(skill, key)
  defp field(%ActorBox.PyJSON.Object{} = skill, key), do: ActorBox.PyJSON.Object.get(skill, key)

  defp escape(text),
    do:
      text
      |> String.replace("&", "&amp;")
      |> String.replace("<", "&lt;")
      |> String.replace(">", "&gt;")

  @doc """
  `merge_skills_by_name(primary, secondary)`: `primary` in order, then each
  `secondary` skill whose name is new.
  """
  def merge_skills_by_name(primary, secondary) do
    seen = MapSet.new(primary, &field(&1, "name"))

    {added, _} =
      Enum.reduce(secondary, {[], seen}, fn skill, {added, seen} ->
        name = field(skill, "name")

        if MapSet.member?(seen, name),
          do: {added, seen},
          else: {[skill | added], MapSet.put(seen, name)}
      end)

    primary ++ Enum.reverse(added)
  end
end
