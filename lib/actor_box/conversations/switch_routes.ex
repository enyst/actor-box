defmodule ActorBox.Conversations.SwitchRoutes do
  @moduledoc """
  Switching a conversation's model (`conversation_router.py`):
  `POST /api/conversations/{id}/switch_llm`, `/switch_profile` and
  `/switch_reasoning_effort`. Each body is FastAPI's embedded body (one
  field, `Body(..., embed=True)`); the conversation is woken, then the
  switch runs in `ActorBox.Conversations.Run`. An unknown conversation is
  a bare 404; a refused switch (an ACP agent, an effort the model lacks, an
  invalid or corrupted profile) a 400 with its message.
  """

  alias ActorBox.{PyJSON, Requests}
  alias ActorBox.Conversations.{API, Lifecycle, Run}
  alias ActorBox.Profiles.LLMStore
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model

  @not_found {:json, 404, PyJSON.object(detail: "Not Found")}

  @doc "`switch_conversation_llm`."
  def switch_llm(conversation_id, body) do
    with_body(conversation_id, body, "llm", &llm_field/1, fn hex, llm ->
      Lifecycle.with_woken(
        hex,
        fn dir, cipher, _entry ->
          # Secrets an `encrypted` read gave out come back decrypted; a
          # referenced provider connection is resolved before the switch.
          llm = LLMStore.decrypt_incoming(llm, cipher)

          case LLMStore.resolve(store(), llm, cipher) do
            {:ok, llm} -> answer(Run.switch_llm(dir, hex, cipher, llm))
            {:error, {:provider_missing, message}} -> {:json, 422, PyJSON.object(detail: message)}
            {:error, other} -> {:unhandled, inspect(other)}
          end
        end,
        @not_found
      )
    end)
  end

  @doc "`switch_conversation_profile`."
  def switch_profile(conversation_id, body) do
    with_body(conversation_id, body, "profile_name", &string_field/1, fn hex, name ->
      Lifecycle.with_woken(
        hex,
        fn dir, cipher, _entry ->
          load = fn -> LLMStore.load(store(), name, cipher) end

          case Run.switch_profile(dir, hex, cipher, name, load) do
            :ok ->
              success()

            {:error, :not_found} ->
              {:json, 404, PyJSON.object(detail: "Profile '#{name}' not found")}

            {:error, {:invalid, message}} ->
              {:json, 400, PyJSON.object(detail: message)}

            {:error, {:provider_missing, message}} ->
              {:json, 400, PyJSON.object(detail: message)}

            {:error, message} when is_binary(message) ->
              {:json, 400, PyJSON.object(detail: message)}

            {:error, other} ->
              {:unhandled, inspect(other)}
          end
        end,
        @not_found
      )
    end)
  end

  @doc "`switch_conversation_reasoning_effort`."
  def switch_reasoning_effort(conversation_id, body) do
    with_body(conversation_id, body, "effort", &optional_string_field/1, fn hex, effort ->
      Lifecycle.with_woken(
        hex,
        fn dir, cipher, _entry ->
          answer(Run.switch_reasoning_effort(dir, hex, cipher, effort))
        end,
        @not_found
      )
    end)
  end

  ## The model router

  @doc "`get_conversation_model_router`; a reader does not wake a conversation."
  def model_router(conversation_id, principal) do
    case API.uuid(conversation_id, ["path", "conversation_id"]) do
      {:ok, hex} ->
        Lifecycle.with_service(hex, principal, &{:json, 200, Run.router_status(&1)}, @not_found)

      {:error, errors} ->
        Requests.unprocessable(errors)
    end
  end

  @doc "`add_conversation_model_router_route`."
  def add_router_route(conversation_id, body) do
    with_request(conversation_id, "AddModelRouterRouteRequest", body, fn hex, request ->
      Lifecycle.with_woken(
        hex,
        fn dir, cipher, _entry ->
          name = Model.get(request, "profile_name")
          load = fn -> LLMStore.load(store(), name, cipher) end
          # `route_request.route_name or route_request.profile_name`.
          route = Model.get(request, "route_name")
          route = if route in [nil, ""], do: name, else: route
          base = Model.get(request, "base_route_name")

          case Run.add_router_route(dir, hex, cipher, name, route, base, load) do
            {:ok, status} ->
              {:json, 200, status}

            {:error, :not_found} ->
              {:json, 404, PyJSON.object(detail: "Profile '#{name}' not found")}

            {:error, {:invalid, message}} ->
              {:json, 400, PyJSON.object(detail: message)}

            {:error, {:provider_missing, message}} ->
              {:json, 400, PyJSON.object(detail: message)}

            {:error, message} when is_binary(message) ->
              {:json, 400, PyJSON.object(detail: message)}

            {:error, other} ->
              {:unhandled, inspect(other)}
          end
        end,
        @not_found
      )
    end)
  end

  @doc "`update_conversation_model_router`."
  def update_router(conversation_id, body) do
    with_request(conversation_id, "ModelRouterUpdateRequest", body, fn hex, request ->
      Lifecycle.with_woken(
        hex,
        fn dir, cipher, _entry ->
          case Run.update_router_selection(dir, hex, cipher, Model.get(request, "selection")) do
            {:ok, status} -> {:json, 200, status}
            {:error, message} -> {:json, 400, PyJSON.object(detail: message)}
          end
        end,
        @not_found
      )
    end)
  end

  @doc "`update_conversation_secrets`."
  def update_secrets(conversation_id, body) do
    with_request(conversation_id, "UpdateSecretsRequest", body, fn hex, request ->
      Lifecycle.with_woken(
        hex,
        fn dir, cipher, _entry ->
          :ok = Run.update_secrets(dir, hex, cipher, Model.get(request, "secrets"))
          success()
        end,
        @not_found
      )
    end)
  end

  @doc "POST /api/conversations/{id}/mcp (`add_conversation_mcp_servers`)."
  def add_mcp_servers(conversation_id, body) do
    with_request(conversation_id, "AddMCPServersRequest", body, fn hex, request ->
      Lifecycle.with_woken(
        hex,
        fn dir, cipher, _entry ->
          servers = Model.get(request, "mcp_servers") || %ActorBox.PyJSON.Object{}
          answer(Run.add_mcp_servers(dir, hex, cipher, servers))
        end,
        @not_found
      )
    end)
  end

  @doc "POST /api/conversations/{id}/condense (`condense_conversation`)."
  def condense(conversation_id) do
    case API.uuid(conversation_id, ["path", "conversation_id"]) do
      {:ok, hex} ->
        Lifecycle.with_woken(
          hex,
          fn dir, cipher, _entry ->
            case Run.condense_now(dir, hex, cipher) do
              :ok ->
                success()

              {:conflict, message} ->
                {:json, 409, PyJSON.object(detail: message)}

              # NoCondensationAvailableException escapes the route: the
              # server's 500 with a fresh error id.
              {:error, message} ->
                {:unhandled, message}
            end
          end,
          {:json, 404, PyJSON.object(detail: "Conversation not found")}
        )

      {:error, errors} ->
        Requests.unprocessable(errors)
    end
  end

  # FastAPI's request validation of a whole-body model: the path's errors,
  # then the body's.
  defp with_request(conversation_id, model, body, fun) do
    path = API.uuid(conversation_id, ["path", "conversation_id"])
    request = Requests.body(model, body)

    case {path, request} do
      {_, {:error, response}} ->
        response

      {{:ok, hex}, {:ok, request}} ->
        fun.(hex, request)

      _ ->
        path_errors = with {:error, errors} <- path, do: errors
        body_errors = with {:errors, errors} <- request, do: errors
        path_errors = if is_list(path_errors), do: path_errors, else: []
        body_errors = if is_list(body_errors), do: body_errors, else: []
        Requests.unprocessable(path_errors ++ body_errors)
    end
  end

  defp answer(:ok), do: success()
  defp answer({:error, message}), do: {:json, 400, PyJSON.object(detail: message)}

  defp success, do: {:json, 200, PyJSON.object(success: true)}

  defp store, do: LLMStore.new(ActorBox.Settings.Store.default_dir())

  # FastAPI: the path's errors, then the body field's.
  defp with_body(conversation_id, body, field, check, fun) do
    path = API.uuid(conversation_id, ["path", "conversation_id"])

    value =
      case body do
        %Object{} = object -> check.(Object.fetch(object, field))
        nil -> check.(:error)
        other -> {:errors, [not_object(other)]}
      end

    case {path, value} do
      {_, {:error, response}} ->
        response

      {{:ok, hex}, {:ok, value}} ->
        fun.(hex, value)

      _ ->
        path_errors = with {:error, errors} <- path, do: errors
        path_errors = if is_list(path_errors), do: path_errors, else: []
        body_errors = with {:errors, errors} <- value, do: errors
        body_errors = if is_list(body_errors), do: body_errors, else: []

        body_errors =
          Enum.map(body_errors, fn error ->
            if Object.get(error, "type") == "missing", do: error, else: put_field(error, field)
          end)

        Requests.unprocessable(path_errors ++ body_errors)
    end
  end

  defp put_field(error, field) do
    loc = Object.get(error, "loc")
    Object.put(error, "loc", ["body", field | Enum.drop(loc, 1)])
  end

  # A missing embedded field: `loc` names it and `input` is None.
  defp missing(field),
    do: PyJSON.object(type: "missing", loc: ["body", field], msg: "Field required", input: nil)

  defp not_object(_body),
    do:
      PyJSON.object(
        type: "model_attributes_type",
        loc: ["body"],
        msg: "Input should be a valid dictionary or object to extract fields from",
        input: nil
      )

  # A required embedded field given as null is missing too (FastAPI).
  defp llm_field(:error), do: {:errors, [missing("llm")]}
  defp llm_field({:ok, nil}), do: llm_field(:error)

  defp llm_field({:ok, value}) do
    case Requests.body("LLM", value) do
      {:ok, llm} -> {:ok, llm}
      {:errors, errors} -> {:errors, errors}
      {:error, _} = error -> error
    end
  end

  defp string_field(:error), do: {:errors, [missing("profile_name")]}
  defp string_field({:ok, nil}), do: string_field(:error)
  defp string_field({:ok, value}) when is_binary(value), do: {:ok, value}

  defp string_field({:ok, value}),
    do:
      {:errors,
       [
         PyJSON.object(
           type: "string_type",
           loc: ["body"],
           msg: "Input should be a valid string",
           input: value
         )
       ]}

  defp optional_string_field(:error), do: {:ok, nil}
  defp optional_string_field({:ok, nil}), do: {:ok, nil}
  defp optional_string_field(other), do: string_field(other)
end
