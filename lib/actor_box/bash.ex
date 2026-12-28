defmodule ActorBox.Bash do
  @moduledoc """
  The bash event services (`bash_service.py`'s `BashEventService`):
  commands run outside any agent, their output stored as events in a
  directory (`ActorBox.Bash.Store`) and published to the bash socket.

  A service is `%{dir:, default_cwd:, cipher:}`: the server's own
  (`service/0`, `OH_BASH_EVENTS_DIR`, no default `cwd`) or a
  conversation's (`conversation_service/2`, its `bash_events` folder, its
  workspace as the default `cwd`). Each command runs in its own process
  (`ActorBox.Bash.Runner`); the running ones are kept by command id, so a
  stop reaches only its own command.

  Not ported: the retention loop (`OH_BASH_EVENTS_RETENTION_SECONDS`).
  """

  alias ActorBox.Bash.{Runner, Store}
  alias ActorBox.Config
  alias ActorBox.PyJSON.Object

  @running __MODULE__.Running
  @subscribers __MODULE__.Subscribers
  @max_subscribers 50

  @doc false
  def start_table do
    # The table's owner lives as long as the application.
    Agent.start_link(
      fn -> :ets.new(@running, [:named_table, :public, :set]) end,
      name: @running
    )
  end

  @doc "The server's own service."
  def service(config \\ Config.current()) do
    %{
      dir: Path.absname(config.extra["bash_events_dir"] || "workspace/bash_events"),
      default_cwd: nil,
      cipher: ActorBox.Conversations.Store.cipher(config)
    }
  end

  @doc "A conversation's service: its `bash_events` folder and workspace."
  def conversation_service(conv_dir, working_dir),
    do: %{
      dir: Path.absname(Path.join(conv_dir, "bash_events")),
      default_cwd: working_dir,
      cipher: ActorBox.Conversations.Store.cipher()
    }

  @doc """
  `start_bash_command`: the `BashCommand` (saved and published) and the
  pid of the process running it.
  """
  def start(service, %Object{} = request) do
    # `request.cwd or self.default_cwd`: an empty cwd is the default.
    cwd =
      if Object.get(request, "cwd") in [nil, ""],
        do: service.default_cwd,
        else: Object.get(request, "cwd")

    command = Store.command(Object.get(request, "command"), cwd, Object.get(request, "timeout"))
    Store.save(service.dir, command, service.cipher)
    publish(service, command)

    # Registered before it runs, so a stop racing the spawn finds it and
    # a quick command's end cannot precede its registration.
    {:ok, pid} =
      Task.Supervisor.start_child(__MODULE__.Runners, fn ->
        receive do
          :go -> Runner.run(service, command)
        end
      end)

    :ets.insert(@running, {{service.dir, Object.get(command, "id")}, pid})
    send(pid, :go)
    {:ok, command, pid}
  end

  @doc false
  def finished(service, id), do: :ets.delete(@running, {service.dir, id})

  @doc """
  `stop_bash_command`: `true` when the command is known to this service
  (signalled now: SIGTERM to its process group, SIGKILL a second later),
  `false` for an id that is not running here.
  """
  def stop(service, id) do
    case :ets.lookup(@running, {service.dir, id}) do
      [{_, pid}] ->
        ref = Process.monitor(pid)
        send(pid, {:stop, self(), ref})

        receive do
          {^ref, :stopped} ->
            Process.demonitor(ref, [:flush])

          {:DOWN, ^ref, :process, _, _} ->
            :ok
        end

        true

      [] ->
        false
    end
  end

  @doc "Wait for a command's process to finish."
  def await(pid) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    end
  end

  ## Subscribers

  @doc "Subscribe the calling process to `service`'s events: `{:bash_event, event}` messages."
  def subscribe(service) do
    if Registry.count_match(@subscribers, service.dir, :_) >= @max_subscribers do
      {:error, :max_subscribers}
    else
      {:ok, _} = Registry.register(@subscribers, service.dir, nil)
      :ok
    end
  end

  @doc false
  def publish(service, event) do
    Registry.dispatch(@subscribers, service.dir, fn entries ->
      for {pid, _} <- entries, do: send(pid, {:bash_event, event})
    end)
  end
end
