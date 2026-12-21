defmodule ActorBox.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    :persistent_term.put({ActorBox, :started_at}, System.monotonic_time(:millisecond))

    children =
      if Application.get_env(:actor_box, :serve, true) do
        [
          {Bandit,
           plug: ActorBox.Router, ip: ActorBox.Config.bind_ip(), port: ActorBox.Config.port()}
        ]
      else
        []
      end

    Supervisor.start_link(children, strategy: :one_for_one, name: ActorBox.Supervisor)
  end
end
