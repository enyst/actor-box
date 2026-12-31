defmodule ActorBox.Access do
  @moduledoc """
  Which role a request needs, and the log of every write that passes, as in
  the Python server's `access.py`.

  Two roles, no owners: a reader may call every route that only reads, a
  writer every route. The reader routes come from the contract
  (`ActorBox.Contract.reader_route?/1`); every other route writes, whatever
  its method, and so does any request carrying `X-Expose-Secrets` and every
  inbound socket frame other than the auth frame.

  Once issuer keys are configured, each write that passes is appended as
  one JSON line to `auth_log.jsonl` in the state folder (`OH_PERSISTENCE_DIR`,
  default `~/.openhands`). A write whose line cannot be saved is refused.
  """

  alias ActorBox.Auth.Principal
  alias ActorBox.Config

  @doc """
  Check that `principal` may make `request`: `%{route:, params:,
  expose_secrets:}` for HTTP, `%{socket: true, route:, params:}` for an
  inbound socket frame. Returns `:ok`, `{:error, :forbidden}` or `{:error, :unavailable}`.
  """
  def authorize(%Config{} = config, %Principal{} = principal, request) do
    cond do
      required_role(request) == :read -> :ok
      principal.role != :write -> {:error, :forbidden}
      config.auth_public_keys == [] -> :ok
      true -> log_write(principal, request)
    end
  end

  defp required_role(%{socket: true}), do: :write

  defp required_role(%{route: route, expose_secrets: expose?}) do
    if not expose? and ActorBox.Contract.reader_route?(route), do: :read, else: :write
  end

  defp log_write(principal, request) do
    append(auth_log_path(), principal, request.route.method, request.route.path, request.params,
      conversation: acting_conversation(principal, Map.get(request, :headers, []))
    )
  end

  # acting_conversation: the conversation a caller without a subject (a
  # project tool on the internal credential) says it acts for, cut to 64
  # characters; only for attribution.
  @doc false
  def acting_conversation(%Principal{subject: nil}, headers) do
    case List.keyfind(headers, "x-openhands-conversation", 0) do
      {_, value} ->
        value = value |> String.trim() |> String.slice(0, 64)
        if value != "", do: value

      nil ->
        nil
    end
  end

  def acting_conversation(_principal, _headers), do: nil

  @doc "Where writes are logged."
  def auth_log_path do
    base = System.get_env("OH_PERSISTENCE_DIR") || Path.join(System.user_home!(), ".openhands")
    Path.join(base, "auth_log.jsonl")
  end

  @doc """
  Append one line for a write. Never holds bodies, queries or headers
  other than the acting conversation (`conversation:`) and the person an
  agent posts for.
  """
  def append(path, %Principal{} = principal, method, route, params, opts \\ []) do
    fields =
      [
        time: timestamp(),
        credential: credential(principal.kind),
        subject: principal.subject,
        name: principal.name,
        method: method,
        route: route,
        params: Map.new(params, fn {k, v} -> {to_string(k), to_string(v)} end)
      ] ++
        if(opts[:conversation], do: [conversation: opts[:conversation]], else: []) ++
        case principal.on_behalf_of do
          {id, name} -> [on_behalf_of: ActorBox.PyJSON.object(id: id, name: name)]
          nil -> []
        end

    line =
      ActorBox.PyJSON.encode_ascii!(ActorBox.PyJSON.object(fields)) <> "\n"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- regular_or_absent(path),
         :ok <- File.write(path, line, [:append]),
         :ok <- File.chmod(path, 0o600) do
      :ok
    else
      _ -> {:error, :unavailable}
    end
  end

  defp regular_or_absent(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} -> :ok
      {:error, :enoent} -> :ok
      _ -> {:error, :not_regular}
    end
  end

  defp credential(:session_api_key), do: "session_api_key"
  defp credential(:jwt), do: "jwt"
  defp credential(:internal), do: "internal"
  defp credential(:anonymous), do: "anonymous"

  # Python's datetime.isoformat(timespec="milliseconds") for UTC.
  defp timestamp do
    now = DateTime.utc_now()
    ms = now.microsecond |> elem(0) |> div(1000)

    Calendar.strftime(now, "%Y-%m-%dT%H:%M:%S") <>
      "." <> String.pad_leading(Integer.to_string(ms), 3, "0") <> "+00:00"
  end
end
