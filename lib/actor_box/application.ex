defmodule ActorBox.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    :persistent_term.put({ActorBox, :started_at}, System.monotonic_time(:millisecond))
    config = ActorBox.Config.load()
    ActorBox.Config.put(config)
    ActorBox.Init.boot(config)

    listener =
      case Application.get_env(:actor_box, :listen) do
        {ip, port} -> [{Bandit, plug: ActorBox.Router, ip: ip, port: port}]
        nil -> []
      end

    children = [ActorBox.Init | listener]

    Supervisor.start_link(children, strategy: :one_for_one, name: ActorBox.Supervisor)
  end
end
