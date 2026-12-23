defmodule ActorBox.Conversations.Subscribers do
  @moduledoc """
  The sockets subscribed to a conversation's events (Python's
  `EventService._pub_sub`), keyed by the conversation's directory.

  A socket process registers itself; then:

    * `ActorBox.Conversations.EventLog.append/4` sends each appended event,
      with its seq, as `{:conversation_event, seq, event}`;
    * a published event that is not logged (the `full_state` snapshot after
      a pause) comes as `{:conversation_event, nil, event}`;
    * archiving and deleting close them: `{:conversation_close, code, reason}`.

  A conversation with a subscriber is not evicted for idleness
  (`EventService.is_idle_evictable`).
  """

  @registry __MODULE__

  def child_spec(_opts), do: Registry.child_spec(keys: :duplicate, name: @registry)

  @doc "Subscribe the calling process to `conv_dir`'s events."
  def subscribe(conv_dir) do
    {:ok, _} = Registry.register(@registry, key(conv_dir), nil)
    :ok
  end

  @doc "Whether any socket is subscribed to `conv_dir`."
  def any?(conv_dir), do: Registry.lookup(@registry, key(conv_dir)) != []

  @doc "Send `event` (seq or nil) to every subscriber of `conv_dir`."
  def publish(conv_dir, seq, event), do: dispatch(conv_dir, {:conversation_event, seq, event})

  @doc "Close every subscriber of `conv_dir` with `code` and `reason`."
  def close(conv_dir, code, reason), do: dispatch(conv_dir, {:conversation_close, code, reason})

  defp dispatch(conv_dir, message) do
    if Process.whereis(@registry) do
      for {pid, _} <- Registry.lookup(@registry, key(conv_dir)), do: send(pid, message)
    end

    :ok
  end

  defp key(conv_dir), do: Path.expand(conv_dir)
end
