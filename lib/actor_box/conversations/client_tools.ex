defmodule ActorBox.Conversations.ClientTools do
  @moduledoc """
  The SDK's client-defined tools (`openhands/sdk/tool/client_tool.py`):
  tools a client such as Canvas declares in `POST /api/conversations`
  (`client_tools`, each a `ClientToolSpec`) and runs itself.

  `register/2` is `register_client_tools`: names must be unique in the
  request, must not be a tool the server registers itself, and keep one
  parameters schema for the life of the process (the SDK's generated
  `ClientAction_<name>` kind is process-global). Each spec becomes the
  agent tool `Tool(name, params={"spec": spec.model_dump()})`.

  A refusal is `ClientToolRegistrationError`, a 422 with the message as
  `detail`.
  """

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.{Model, Validators}

  @key {__MODULE__, :schemas}
  @fields {__MODULE__, :fields}

  @doc """
  `{:ok, [tool]}` (`Tool` models) for the request's specs, or
  `{:error, answer}`. `server_tools` are the names the server registers.
  """
  def register([], _server_tools), do: {:ok, []}

  def register(specs, server_tools) do
    names = Enum.map(specs, &Model.get(&1, "name"))

    with :ok <- unique(names),
         :ok <- no_collision(names, server_tools) do
      :global.trans({__MODULE__, self()}, fn -> register_schemas(specs) end)
    end
  end

  defp unique(names) do
    case names -- Enum.uniq(names) do
      [] ->
        :ok

      [name | _] ->
        refuse(
          "Duplicate client tool name #{Validators.py_repr(name)} in one registration request. Client tool names must be unique."
        )
    end
  end

  defp no_collision(names, server_tools) do
    case Enum.find(names, &(&1 in server_tools)) do
      nil ->
        :ok

      name ->
        refuse(
          "Client tool name #{Validators.py_repr(name)} collides with an existing non-client tool. Choose a unique client tool name."
        )
    end
  end

  defp register_schemas(specs) do
    known = :persistent_term.get(@key, %{})

    conflict =
      Enum.find(specs, fn spec ->
        case Map.fetch(known, Model.get(spec, "name")) do
          {:ok, schema} -> schema != canonical(Model.get(spec, "parameters"))
          :error -> false
        end
      end)

    if conflict do
      refuse(
        "Client tool #{Validators.py_repr(Model.get(conflict, "name"))} is already registered with a different parameters schema. Client tool names must map to a single, stable schema within a process."
      )
    else
      known =
        Enum.reduce(specs, known, fn spec, acc ->
          Map.put_new(acc, Model.get(spec, "name"), canonical(Model.get(spec, "parameters")))
        end)

      :persistent_term.put(@key, known)

      fields =
        Enum.reduce(specs, :persistent_term.get(@fields, %{}), fn spec, acc ->
          Map.put_new(acc, "ClientAction_" <> Model.get(spec, "name"), field_names(spec))
        end)

      :persistent_term.put(@fields, fields)
      {:ok, Enum.map(specs, &tool/1)}
    end
  end

  defp tool(spec) do
    params = PyJSON.object(spec: Model.dump(spec, :plaintext))
    Model.nested!("Tool", PyJSON.object(name: Model.get(spec, "name"), params: params), %{})
  end

  # Python dict equality: key order does not count, 1 == 1.0.
  defp canonical(%Object{pairs: pairs}),
    do: {:object, pairs |> Enum.map(fn {k, v} -> {k, canonical(v)} end) |> Enum.sort()}

  defp canonical(list) when is_list(list), do: Enum.map(list, &canonical/1)
  defp canonical(n) when is_integer(n) and not is_boolean(n), do: n * 1.0
  defp canonical(other), do: other

  defp refuse(message), do: {:error, {:json, 422, %{detail: message}}}

  @doc """
  `_prepare_persisted_runtime`'s `register_client_tools(stored.client_tools)`
  on reopening a conversation: its specs' kinds become known to this
  process (a name already known keeps its schema).
  """
  def restore(specs) when is_list(specs) and specs != [] do
    :global.trans({__MODULE__, self()}, fn ->
      known =
        Enum.reduce(specs, :persistent_term.get(@key, %{}), fn spec, acc ->
          Map.put_new(acc, Model.get(spec, "name"), canonical(Model.get(spec, "parameters")))
        end)

      fields =
        Enum.reduce(specs, :persistent_term.get(@fields, %{}), fn spec, acc ->
          Map.put_new(acc, "ClientAction_" <> Model.get(spec, "name"), field_names(spec))
        end)

      :persistent_term.put(@key, known)
      :persistent_term.put(@fields, fields)
    end)

    :ok
  end

  def restore(_), do: :ok

  defp field_names(spec) do
    case Model.get(spec, "parameters") do
      %Object{} = schema ->
        case Object.get(schema, "properties") do
          %Object{} = props -> Object.keys(props)
          _ -> []
        end

      _ ->
        []
    end
  end

  @doc """
  A client action as its generated model dumps it: every field of the
  registered schema, in order (nil when unset), then `kind`. An action
  whose kind is not registered in this process is left as it is.
  """
  def complete(kind, %Object{} = action) do
    case Map.fetch(:persistent_term.get(@fields, %{}), kind) do
      {:ok, names} ->
        %Object{pairs: Enum.map(names, &{&1, Object.get(action, &1)}) ++ [{"kind", kind}]}

      :error ->
        action
    end
  end

  @doc "Forget the registered schemas (tests: a fresh process)."
  def reset do
    :persistent_term.erase(@key)
    :persistent_term.erase(@fields)
  end

  @doc """
  The `ClientToolSpec` a persisted agent tool carries (`params.spec`, its
  name the tool's), or nil (`extract_client_tool_specs`).
  """
  def spec(%Object{} = tool) do
    with %Object{} = params <- Object.get(tool, "params"),
         %Object{} = raw <- Object.get(params, "spec"),
         {:ok, spec} <- Model.validate("ClientToolSpec", raw),
         true <- Model.get(spec, "name") == Object.get(tool, "name") do
      Model.dump(spec, :plaintext)
    else
      _ -> nil
    end
  end
end
