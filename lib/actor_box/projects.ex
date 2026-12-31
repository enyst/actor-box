defmodule ActorBox.Projects do
  @moduledoc """
  Projects (`ProjectService` and the projects router's records): named
  groups of conversations led by a coordinator, behind the `projects`
  experimental feature.

  Membership is not stored on the project: a conversation is a member when
  its `project` tag names an existing project and Projects is on
  (`member_of/1`). Any other `project` tag is an ordinary tag. A member's
  attention tags are the server's even with the inbox off (`tracks?/1`),
  and its reserved tags are the server's alone (`server_owned/1`).
  """

  alias ActorBox.Projects.Store
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Experimental

  @tag "project"
  @board_tags ~w(resolved resolvenote turn ask)
  # RESERVED_TAG_KEYS: the board's, the project tag and the pull requests.
  @reserved ~w(project prs resolved resolvenote turn ask)

  def tag, do: @tag
  def reserved_tags, do: @reserved

  @doc "Whether the user has Projects on right now."
  def enabled?, do: Experimental.enabled_now?("projects")

  @doc "The projects (`[]` when there is no file or it does not load)."
  def all do
    case Store.load(Store.default_dir()) do
      {:ok, projects} when is_list(projects) -> projects
      _ -> []
    end
  end

  @doc "`member_of`: the project a conversation with `tags` is a member of, or nil."
  def member_of(%Object{} = tags) do
    case Object.get(tags, @tag) do
      hex when is_binary(hex) and hex != "" ->
        if enabled?(), do: Enum.find(all(), &(Object.get(&1, "id") == hex))

      _ ->
        nil
    end
  end

  def member_of(_), do: nil

  @doc "`AttentionService.tracks`: the inbox is on, or it is a project's member."
  def tracks?(tags), do: ActorBox.Inbox.enabled?() or member_of(tags) != nil

  @doc """
  `server_owned_tags`: the keys a client cannot change on a conversation
  with `tags`: a member's reserved tags, or with the inbox on the board's.
  """
  def server_owned(tags) do
    cond do
      member_of(tags) != nil -> @reserved
      ActorBox.Inbox.enabled?() -> @board_tags
      true -> []
    end
  end

  @doc """
  A new project id (32 hex digits). Tests set `:project_ids` to a function
  of no arguments, as the recorder fixes Python's `uuid4`.
  """
  def new_id do
    case Application.get_env(:actor_box, :project_ids) do
      fun when is_function(fun, 0) -> fun.()
      _ -> ActorBox.Wire.uuid_hex()
    end
  end

  @doc """
  The id (dashed) of a coordinator the server starts
  (`project_service.uuid4`). Tests set `:coordinator_ids`.
  """
  def new_coordinator_id, do: seam(:coordinator_ids)

  @doc """
  The id (dashed) of a predefined project profile
  (`project_profiles.uuid4`). Tests set `:project_profile_ids`.
  """
  def new_profile_id, do: seam(:project_profile_ids)

  defp seam(key) do
    case Application.get_env(:actor_box, key) do
      fun when is_function(fun, 0) -> fun.()
      _ -> ActorBox.Wire.uuid4()
    end
  end
end
