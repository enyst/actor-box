defmodule ActorBox.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    :persistent_term.put({ActorBox, :started_at}, System.monotonic_time(:millisecond))
    ActorBox.IdleClock.boot()
    ActorBox.InternalCredential.boot()
    config = ActorBox.Config.load()
    ActorBox.Config.put(config)
    ActorBox.Init.boot(config)
    ActorBox.Static.boot(config)

    listener =
      case Application.get_env(:actor_box, :listen) do
        {ip, port} ->
          [{Bandit, plug: ActorBox.Router, ip: ip, port: port, http_options: [compress: false]}]

        nil ->
          []
      end

    children = [
      ActorBox.Init,
      ActorBox.WorkspaceSessions,
      ActorBox.Conversations.Catalog,
      ActorBox.Conversations.Subscribers,
      ActorBox.Conversations.StateLock,
      ActorBox.Conversations.RunSlots,
      ActorBox.Tools.Terminal.Sessions,
      ActorBox.Secrets.Registry,
      ActorBox.LLM.HTTPProfile,
      ActorBox.VSCode,
      # Before the conversations: their loads start followers.
      %{
        id: ActorBox.Inbox.Supervisor,
        type: :supervisor,
        start:
          {Supervisor, :start_link,
           [
             ActorBox.Inbox.Outcome.children(),
             [strategy: :one_for_all, name: ActorBox.Inbox.Supervisor]
           ]}
      },
      ActorBox.MCP.Sessions,
      ActorBox.IntelligentUI,
      # Started before the runners, so it outlives them at shutdown (a
      # runner's last act is to unregister its command).
      %{id: ActorBox.Bash.Running, start: {ActorBox.Bash, :start_table, []}},
      {Registry, keys: :duplicate, name: ActorBox.Bash.Subscribers},
      {Task.Supervisor, name: ActorBox.Bash.Runners},
      ActorBox.Conversations.Run,
      ActorBox.Conversations.Goal,
      {Task.Supervisor, name: ActorBox.Conversations.RunSupervisor},
      ActorBox.Conversations.Loaded | listener
    ]

    with {:ok, pid} <-
           Supervisor.start_link(children, strategy: :one_for_one, name: ActorBox.Supervisor) do
      # Conversations left running by a crash become error, as Python's
      # ConversationService does on start.
      Task.start(fn ->
        try do
          ActorBox.Conversations.Lifecycle.recover_running_conversations()
        rescue
          _ -> :ok
        end
      end)

      {:ok, pid}
    end
  end
end
