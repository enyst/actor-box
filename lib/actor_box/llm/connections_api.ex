defmodule ActorBox.LLM.ConnectionsAPI do
  @moduledoc """
  The Python server's `provider_connections_router.py`:
  `/api/llm/provider-connections` (list, create) and
  `/api/llm/provider-connections/{connection_id}` (PATCH, DELETE), with the
  same statuses, bodies and errors. Handlers answer as
  `ActorBox.Settings.API`'s do.
  """

  require Logger

  alias ActorBox.{Cipher, Config, PyJSON, Requests}
  alias ActorBox.LLM.ProviderConnections
  alias ActorBox.Profiles.LLMStore
  alias ActorBox.Secrets.Egress
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.{Model, Store}

  @fields ~w(display_name provider base_url)

  defp cipher, do: Cipher.from_config(Config.current())
  defp dir, do: ProviderConnections.dir(Store.default_dir())

  @doc "`list_provider_connections`."
  def list do
    with {:ok, connections} <- ProviderConnections.list(dir(), cipher()) |> domain() do
      {:json, 200, Enum.map(connections, &response/1)}
    end
  end

  @doc "`create_provider_connection` (201)."
  def create(body) do
    case Requests.body("ProviderConnectionCreateRequest", body) do
      {:ok, request} ->
        now = System.os_time(:second)

        connection =
          ProviderConnections.new(
            id: id_prefix(Model.get(request, "api_key")) <> ActorBox.Wire.uuid_hex(),
            display_name: Model.get(request, "display_name"),
            provider: Model.get(request, "provider"),
            api_key: Model.get(request, "api_key"),
            base_url: Model.get(request, "base_url"),
            created_at: now,
            updated_at: now
          )

        case ProviderConnections.create(dir(), connection, cipher()) do
          :ok ->
            Logger.info("Created LLM provider connection",
              connection_id: Model.get(connection, "id")
            )

            {:json, 201, response(connection)}

          {:error, :limit} ->
            {:json, 409,
             %{
               detail: "Provider connection limit reached (64). Delete one before adding another."
             }}

          error ->
            domain(error)
        end

      {:errors, errors} ->
        Requests.unprocessable(errors)

      {:error, response} ->
        response
    end
  end

  # A connection created with a gate reference gets the reserved id prefix.
  defp id_prefix(api_key),
    do: if(Egress.protected?(api_key), do: Egress.connection_prefix(), else: "")

  @doc "`update_provider_connection`: only the fields sent."
  def update(id, body) do
    with {:ok, request} <- request("ProviderConnectionUpdateRequest", body),
         sent = Enum.filter(Object.keys(body), &(&1 in ["api_key" | @fields])),
         :ok <-
           if(sent == [],
             do: unprocessable("Provide at least one provider connection field to update"),
             else: :ok
           ),
         {:ok, connection} <- ProviderConnections.get(dir(), id, cipher()) |> domain(),
         :ok <- if(connection == nil, do: not_found(id), else: :ok),
         :ok <-
           if("api_key" in sent and Model.get(request, "api_key") == nil,
             do: unprocessable("api_key cannot be cleared; provide a new key to rotate it"),
             else: :ok
           ) do
      updated =
        Enum.reduce(sent, Model.put(connection, "updated_at", System.os_time(:second)), fn field,
                                                                                           acc ->
          Model.put(acc, field, Model.get(request, field))
        end)

      case ProviderConnections.update(dir(), updated, cipher()) do
        :ok ->
          Logger.info("Updated LLM provider connection", connection_id: id)
          {:json, 200, response(updated)}

        {:error, :not_found} ->
          {:json, 404, %{detail: "Provider connection '#{id}' not found"}}

        error ->
          domain(error)
      end
    end
  end

  @doc "`delete_provider_connection`: refused while a profile or the settings use it."
  def delete(id) do
    profile_dir = Store.default_dir()

    with {:ok, connection} <- ProviderConnections.get(dir(), id, cipher()) |> domain(),
         :ok <- if(connection == nil, do: not_found(id), else: :ok),
         :ok <- require_unreferenced(profile_dir, id) do
      case ProviderConnections.delete(dir(), id, cipher()) do
        :ok ->
          Logger.info("Deleted LLM provider connection", connection_id: id)
          {:json, 200, response(connection, false)}

        {:error, :not_found} ->
          {:json, 404, %{detail: "Provider connection '#{id}' not found"}}

        error ->
          domain(error)
      end
    end
  end

  # _raise_if_connection_is_referenced.
  defp require_unreferenced(profile_dir, id) do
    with {:ok, summaries} <-
           profile_dir |> LLMStore.new() |> LLMStore.list_summaries() |> domain() do
      names =
        for(s <- summaries, s.provider_connection_id == id, do: s.name) |> Enum.sort()

      active? = active_settings_reference?(profile_dir, id)

      reasons =
        if(names == [], do: [], else: ["referenced by LLM profile(s): #{Enum.join(names, ", ")}"]) ++
          if active?, do: ["referenced by the active agent settings"], else: []

      if reasons == [],
        do: :ok,
        else:
          {:error,
           {:json, 409,
            %{
              detail:
                "Provider connection cannot be deleted while it is " <>
                  Enum.join(reasons, " and ") <>
                  ". Update those references before deleting it."
            }}}
    end
  end

  defp active_settings_reference?(profile_dir, id) do
    case Store.load(Store.new(profile_dir, cipher())) do
      {:ok, nil} ->
        false

      {:ok, settings} ->
        agent = Model.get(settings, "agent_settings")

        agent.name in ["OpenHandsAgentSettings", "LLMAgentSettings"] and
          Model.get(Model.get(agent, "llm"), "provider_connection_id") == id

      {:error, _} ->
        false
    end
  end

  # ProviderConnectionResponse.
  defp response(connection, key_set \\ nil) do
    key_set =
      if key_set == nil, do: ProviderConnections.api_key_value(connection) != nil, else: key_set

    PyJSON.object(
      id: Model.get(connection, "id"),
      display_name: Model.get(connection, "display_name"),
      provider: Model.get(connection, "provider"),
      base_url: Model.get(connection, "base_url"),
      created_at: Model.get(connection, "created_at"),
      updated_at: Model.get(connection, "updated_at"),
      api_key_set: key_set
    )
  end

  defp request(name, body) do
    case Requests.body(name, body) do
      {:ok, model} -> {:ok, model}
      {:errors, errors} -> {:error, Requests.unprocessable(errors)}
      {:error, response} -> {:error, response}
    end
  end

  defp unprocessable(detail), do: {:error, {:json, 422, %{detail: detail}}}

  defp not_found(id),
    do: {:error, {:json, 404, %{detail: "Provider connection '#{id}' not found"}}}

  @doc false
  # The stores' domain errors as the server's error table answers them.
  def domain({:ok, _} = ok), do: ok
  def domain(:ok), do: :ok
  def domain({:error, {:invalid, message}}), do: {:error, {:json, 400, %{detail: message}}}
  def domain({:error, {:gate, message}}), do: {:error, Egress.response(message)}

  def domain({:error, {:os, message}}),
    do: {:error, {:unhandled, if(is_binary(message), do: message, else: inspect(message))}}
end
