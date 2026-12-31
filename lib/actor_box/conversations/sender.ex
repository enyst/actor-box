defmodule ActorBox.Conversations.Sender do
  @moduledoc """
  A message one conversation sends another through `POST .../events` with
  `sender_conversation_id`, as `message_sender.sender_message_line` and
  `project_wake.project_sender_line` check and word it.

  The sender must be another existing conversation (archived ones count).
  A sender that is a project's member (Projects on, its project exists)
  may only message conversations of its own project; its message opens
  with a line naming it as the project's coordinator or as another of its
  conversations. Any other sender gets the generic line.
  """

  alias ActorBox.Conversations.API
  alias ActorBox.Projects
  alias ActorBox.Projects.Prompts
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model

  @doc """
  The line a message from `sender_id` (a UUID in any form) to the
  conversation `target_hex`, whose tags are `target_tags`, opens with:
  `{:ok, line}`, or `{:error, detail}` for the 422.
  """
  def line(target_hex, target_tags, sender_id) do
    sender_hex = hex(sender_id)

    if sender_hex == target_hex do
      {:error, "A conversation cannot message itself"}
    else
      case info(sender_hex) do
        nil ->
          {:error, "Sender conversation not found"}

        {title, tags} ->
          case Projects.member_of(tags) do
            nil ->
              {:ok, Prompts.sender_line(title, sender_hex)}

            project ->
              target = Projects.member_of(target_tags || %Object{})

              if target == nil or Object.get(target, "id") != Object.get(project, "id") do
                {:error, "Sender is not a conversation of this project"}
              else
                role =
                  if Object.get(project, "coordinator_conversation_id") == sender_hex,
                    do: :coordinator,
                    else: :worker

                {:ok, Prompts.sender_line(title, sender_hex, role)}
              end
          end
      end
    end
  end

  @doc "`conversation_sender`: the `sender` a message another conversation sent records."
  def sender(sender_id), do: "conversation:" <> hex(sender_id)

  @doc false
  def hex(id), do: id |> to_string() |> String.replace("-", "") |> String.downcase()

  # get_conversation: the catalog's info (title and tags), nil for an
  # unknown or broken conversation.
  defp info(hex) do
    {dir, cipher, catalog} = API.catalog()

    case API.get_info(dir, cipher, catalog, hex) do
      nil -> nil
      info -> {Model.get(info, "title"), tags(Model.get(info, "tags"))}
    end
  end

  defp tags(%Object{} = tags), do: tags
  defp tags(%Model{} = tags), do: Model.dump(tags, :plaintext)
  defp tags(_), do: %Object{}
end
