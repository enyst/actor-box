defmodule ActorBox.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    :persistent_term.put({ActorBox, :started_at}, System.monotonic_time(:millisecond))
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
      ActorBox.Conversations.Loaded | listener
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: ActorBox.Supervisor)
  end
end
