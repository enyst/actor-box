defmodule ActorBox.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    :persistent_term.put({ActorBox, :started_at}, System.monotonic_time(:millisecond))
    ActorBox.Config.put(ActorBox.Config.load())

    children =
      case Application.get_env(:actor_box, :listen) do
        {ip, port} -> [{Bandit, plug: ActorBox.Router, ip: ip, port: port}]
        nil -> []
      end

    Supervisor.start_link(children, strategy: :one_for_one, name: ActorBox.Supervisor)
  end
end
