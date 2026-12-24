defmodule ActorBox.Tools.TaskTracker do
  @moduledoc """
  openhands-tools' `TaskTrackerExecutor`: `plan` replaces the task list
  and saves it to `TASKS.json` in the conversation's directory
  (`json.dump(indent=2)`), `view` shows it. Python keeps the list in
  memory, loaded from the file when the agent starts; here the file is
  read each time, the same list as long as nothing else writes it.
  """

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  @statuses ~w(todo in_progress done)
  @aliases %{"pending" => "todo", "to_do" => "todo", "completed" => "done", "complete" => "done"}

  @doc """
  `TaskItem._normalize_status` on each item of a `task_list` argument, as
  the field validator runs before the value is checked: `{normalized,
  substitutions}`, where substitutions map each changed value back to the
  one sent (pydantic's errors show what was sent).
  """
  def normalize_arguments(%Object{} = arguments) do
    case Object.get(arguments, "task_list") do
      list when is_list(list) ->
        items =
          Enum.map(list, fn
            %Object{} = item ->
              case Object.get(item, "status") do
                status when is_binary(status) -> Object.put(item, "status", status(status))
                _ -> item
              end

            other ->
              other
          end)

        normalized = Object.put(arguments, "task_list", items)

        pairs =
          [{normalized, arguments}, {items, list}] ++
            Enum.zip(items, list)

        {normalized, Enum.reject(pairs, fn {a, b} -> a == b end)}

      _ ->
        {arguments, []}
    end
  end

  def normalize_arguments(other), do: {other, []}

  defp status(value) do
    normalized =
      value |> String.trim() |> String.downcase() |> String.replace(["-", " "], "_")

    cond do
      normalized in @statuses -> normalized
      true -> Map.get(@aliases, normalized, value)
    end
  end

  @doc "Run a validated `TaskTrackerAction` dump: the observation dump."
  def run(%Object{} = action, conv_dir) do
    case Object.get(action, "command") do
      "plan" ->
        tasks = Object.get(action, "task_list") || []
        save(conv_dir, tasks)
        observation("Task list has been updated with #{length(tasks)} item(s).", "plan", tasks)

      "view" ->
        case load(conv_dir) do
          [] ->
            observation(~s(No task list found. Use the "plan" command to create one.), "view", [])

          tasks ->
            observation(format(tasks), "view", tasks)
        end
    end
  end

  defp observation(text, command, tasks) do
    PyJSON.object(
      content: [PyJSON.object(cache_prompt: false, type: "text", text: text)],
      is_error: false,
      command: command,
      task_list: tasks,
      kind: "TaskTrackerObservation"
    )
  end

  defp format(tasks) do
    tasks
    |> Enum.with_index(1)
    |> Enum.map_join(fn {task, i} ->
      icon =
        case Object.get(task, "status") do
          "in_progress" -> "🔄"
          "done" -> "✅"
          _ -> "⏳"
        end

      notes = Object.get(task, "notes") || ""

      "#{i}. #{icon} #{Object.get(task, "title")}\n" <>
        if(notes != "", do: "   #{notes}\n", else: "") <> "\n"
    end)
    |> then(&("# Task List\n\n" <> &1))
    |> String.trim()
  end

  # _load_tasks: a file that cannot be read or checked is an empty list.
  defp load(conv_dir) do
    with {:ok, text} <- File.read(Path.join(conv_dir, "TASKS.json")),
         {:ok, list} when is_list(list) <- PyJSON.decode(text),
         items = Enum.map(list, &item/1),
         false <- Enum.member?(items, :error) do
      items
    else
      _ -> []
    end
  end

  defp item(%Object{} = data) do
    {normalized, _} = normalize_arguments(PyJSON.object(task_list: [data]))
    [data] = Object.get(normalized, "task_list")

    case ActorBox.Settings.Model.validate("TaskItem", data) do
      {:ok, model} -> ActorBox.Settings.Model.dump(model, :plaintext)
      _ -> :error
    end
  end

  defp item(_), do: :error

  defp save(conv_dir, tasks) do
    File.mkdir_p(conv_dir)

    items =
      Enum.map(tasks, fn task ->
        PyJSON.object(
          title: Object.get(task, "title"),
          notes: Object.get(task, "notes"),
          status: Object.get(task, "status")
        )
      end)

    File.write(Path.join(conv_dir, "TASKS.json"), PyJSON.encode_indented!(items))
  end
end
