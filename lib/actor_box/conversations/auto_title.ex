defmodule ActorBox.Conversations.AutoTitle do
  @moduledoc """
  The automatic title (`autotitle`), as the Python server's
  `AutoTitleSubscriber` and `EventService.schedule_auto_title` make it.

  A conversation with `autotitle` and no title gets one after a user
  message with text (its text parts joined with spaces, stripped): in the
  background, at most one at a time per conversation, while the run goes
  on. The title comes from the LLM profile named by `title_llm_profile`
  (when it loads), else from the agent's LLM, asked once
  (`generate_title_with_llm`: no tools, never streamed, the conversation's
  call context). Its answer loses any `<think>` block, is stripped, and is
  cut to 50 characters (47 and `...`). An empty answer, an ACP-managed LLM
  or a failed call fall back to the message itself, cut the same way; a
  failed call also logs a `ConversationErrorEvent` while the conversation
  has no title. Each answer is metered in the conversation's stats when
  the LLM's usage id is one the conversation registered (the agent's, or a
  profile sharing it), as the agent's calls are (logged, not saved).

  The title is saved in `meta.json` with a new `updated_at` (no event),
  unless the conversation got a title meanwhile or is gone.
  """

  require Logger

  alias ActorBox.Conversations.{Lifecycle, Loaded, Run, Store}
  alias ActorBox.LLM.{Call, Client, Error}
  alias ActorBox.Profiles.LLMStore
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model
  alias ActorBox.Settings.Store, as: SettingsStore

  @supervisor ActorBox.Conversations.RunSupervisor
  @max_length 50

  @system "You are a helpful assistant that generates concise, " <>
            "descriptive titles for conversations with OpenHands. " <>
            "OpenHands is a helpful AI agent that can interact " <>
            "with a computer to solve tasks using bash terminal, " <>
            "file editor, and browser. Given a user message, " <>
            "generate a concise, " <>
            "descriptive title for the conversation. Return only " <>
            "the title, with no additional text, quotes, or " <>
            "explanations."

  @doc """
  After a user `message` (its `llm_message`) is logged in the conversation
  of `entry`: start the title's generation if the conversation wants one.
  """
  def schedule(dir, hex, entry, %Object{} = message) do
    conv_dir = Path.join(dir, hex)
    stored = entry.stored

    with true <- Model.get(stored, "autotitle") == true,
         nil <- Model.get(stored, "title"),
         text when is_binary(text) <- message_text(message),
         true <- Run.claim_title(conv_dir) do
      {:ok, pid} =
        Task.Supervisor.start_child(
          @supervisor,
          fn ->
            try do
              generate_and_save(dir, hex, text)
            rescue
              e ->
                Logger.warning(
                  "Auto-title generation failed for conversation #{Store.dashed(hex)}: " <>
                    Exception.message(e)
                )
            after
              Run.release_title(conv_dir)
            end
          end,
          restart: :temporary
        )

      Run.title_task(conv_dir, pid)
      :ok
    else
      _ -> :ok
    end
  end

  @doc "`extract_message_text`: the text parts joined with spaces, stripped; nil when empty."
  def message_text(%Object{} = message) do
    text =
      (Object.get(message, "content") || [])
      |> Enum.filter(&(Object.get(&1, "type") == "text"))
      |> Enum.map_join(" ", &Object.get(&1, "text"))
      |> String.trim()

    if text == "", do: nil, else: text
  end

  defp generate_and_save(dir, hex, text) do
    case Loaded.get(dir, hex) do
      nil ->
        :ok

      entry ->
        llm = title_llm(entry.stored) || agent_llm(entry.state)

        title =
          case Model.get(entry.stored, "title") do
            nil -> generate(dir, hex, text, llm, entry)
            _ -> nil
          end

        Lifecycle.save_title(dir, hex, title || fallback(text))
    end
  end

  # _load_title_llm: the profile named by title_llm_profile, when it loads.
  defp title_llm(stored) do
    case Model.get(stored, "title_llm_profile") do
      name when is_binary(name) and name != "" ->
        store = LLMStore.new(SettingsStore.default_dir())

        case LLMStore.load(store, name, Store.cipher()) do
          {:ok, %Model{} = llm} ->
            Model.dump(llm, :plaintext)

          {:ok, llm} ->
            llm

          error ->
            Logger.warning(
              "Failed to load title LLM profile '#{name}': #{inspect(error)}. " <>
                "Falling back to the agent's LLM."
            )

            nil
        end

      _ ->
        nil
    end
  end

  defp agent_llm(state),
    do: state |> Model.get("agent") |> Model.dump(:plaintext) |> Object.get("llm")

  # generate_title_from_message: the ACP sentinel is never called.
  defp generate(dir, hex, text, llm, entry) do
    if Object.get(llm, "usage_id") == "acp-managed",
      do: nil,
      else: generate_with_llm(dir, hex, text, llm, entry)
  end

  # generate_title_with_llm.
  defp generate_with_llm(dir, hex, text, llm, entry) do
    id = entry.state |> Model.get("id") |> to_string()

    call = %Call{
      # LLM.completion streams only with a token callback, which the
      # title call has none of.
      llm: Object.put(llm, "stream", false),
      messages: [
        %{role: "system", content: [part(@system)]},
        %{role: "user", content: [part(user_prompt(text, Model.get(entry.stored, "prompt")))]}
      ],
      tools: [],
      sync: true,
      context: %{session_id: id, prompt_cache_key: id}
    }

    on_answer = fn response, info ->
      Run.record_answer(dir, hex, call, response, info)
      :ok
    end

    case Client.generate(call, on_answer: on_answer) do
      {:ok, response, _info, _metered} ->
        title = response.content |> to_string() |> strip_reasoning() |> String.trim()

        if title == "" do
          Logger.warning("LLM returned an empty title")
          nil
        else
          cut(title)
        end

      {:error, %Error{} = error} ->
        Logger.warning("Error generating conversation title with LLM: #{error.message}")
        Run.title_error(dir, hex, Error.code(error), error.message)
        nil
    end
  end

  defp part(text), do: %{type: "text", text: text, cache_prompt: false}

  @doc "The user message of the title call: the stored `prompt` template, or the default."
  def user_prompt(message, prompt) do
    template = String.trim(prompt || "")

    if template != "" do
      user =
        template
        |> String.replace("{conversation_content}", message)
        |> String.replace("{max_length}", Integer.to_string(@max_length))

      if String.contains?(template, "{conversation_content}"),
        do: user,
        else: "#{user}\n\nConversation content:\n#{message}"
    else
      "Generate a title (maximum #{@max_length} characters) " <>
        "for a conversation that starts with this message:\n\n#{message}"
    end
  end

  @doc "`strip_reasoning_blocks`: `<think>` blocks out, and an unclosed one to the end."
  def strip_reasoning(text) do
    text
    |> then(&Regex.replace(~r/<think>.*?<\/think>/isu, &1, ""))
    |> then(&Regex.replace(~r/<think>.*/isu, &1, ""))
  end

  @doc "`generate_fallback_title`: the message, stripped and cut."
  def fallback(text), do: text |> String.trim() |> cut()

  # At most 50 characters (code points, as Python counts them): 47 and "...".
  defp cut(title) do
    points = String.codepoints(title)

    if length(points) > @max_length,
      do: Enum.join(Enum.take(points, @max_length - 3)) <> "...",
      else: title
  end
end
