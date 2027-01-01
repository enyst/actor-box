defmodule ActorBox.Settings.Validators do
  @moduledoc """
  The settings models' custom validators: what pydantic runs as
  `model_validator`, `field_validator` and computed fields, which the JSON
  schema cannot express. `ActorBox.Settings.Model` calls these hooks around
  each model and field; each one cites the Python it ports.

  Hooks return `{:ok, value}` or pydantic's errors (`{:error, nil,
  errors}`). A `ValueError` becomes a `value_error` at the model's (or
  field's) location; what Python lets escape pydantic is thrown as
  `{:abort, reason}`.
  """

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.{Migrations, Model}

  @removed_switches ~w(enable_sub_agents enable_switch_llm_tool)

  @agent_settings_union "tagged-union[OpenHandsAgentSettings,LLMAgentSettings,ACPAgentSettings]"

  # The models whose `tags` are `ConversationTags` (and, in the request
  # models, the observability fields their annotated types validate).
  @tagged ~w(StartConversationRequest StoredConversation ConversationState UpdateConversationRequest ForkConversationRequest)
  @observed ~w(StartConversationRequest StoredConversation)
  @span_name ~r/\A[A-Za-z0-9._:\/-]+\z/
  @message_deprecated ~w(cache_enabled vision_enabled function_calling_enabled
                         force_string_serializer send_reasoning_content)

  ## Model before-validators

  @doc false
  # PersistedSettings._normalize_inputs: agent settings through
  # validate_agent_settings(persisted=True), conversation settings through
  # ConversationSettings.from_persisted, in that order. A ValidationError
  # from either becomes PersistedSettings' errors, at its location (the
  # root), so without "agent_settings" in the path.
  def before_model("PersistedSettings", %Object{} = data, loc, ctx) do
    with {:ok, data} <- normalize_agent(data, loc, ctx) do
      normalize_conversation(data, loc)
    end
  end

  # OpenHandsAgentSettings._reject_removed_tool_switches (and LLMAgentSettings,
  # which inherits it).
  def before_model(name, %Object{} = data, loc, _ctx)
      when name in ["OpenHandsAgentSettings", "LLMAgentSettings"],
      do: reject_removed(data, loc)

  # ACPAgentSettings._reject_removed_llm.
  def before_model("ACPAgentSettings", %Object{} = data, loc, _ctx) do
    if Object.has_key?(data, "llm"),
      do:
        Model.value_error(loc, "ACPAgentSettings.llm was removed; use acp_model instead.", data),
      else: reject_removed(data, loc)
  end

  # HookConfig._normalize_hooks_input: the legacy {"hooks": {...}} wrapper
  # unwrapped (its other keys ignored), PascalCase event names made
  # snake_case (an unknown one refused), a name given twice refused.
  def before_model("HookConfig", %Object{} = data, loc, _ctx) do
    with {:ok, inner} <- unwrap_hooks(data, loc), do: normalize_hook_keys(inner, loc)
  end

  # LLM._coerce_inputs (LLM._capture_serialized_is_subscription is read back
  # in the after hook, from the same input).
  def before_model("LLM", %Object{} = data, loc, _ctx), do: coerce_llm(data, loc)

  # RouterLLM._coerce_router_inputs, then LLM._coerce_inputs.
  def before_model("RouterLLM", %Object{} = data, loc, _ctx) do
    d =
      if truthy?(Object.get(data, "model")),
        do: data,
        else: Object.put(data, "model", Object.get(data, "router_name") || "router")

    d =
      if not Object.has_key?(d, "selection") and Object.has_key?(d, "routing_mode") do
        mode = Object.get(d, "routing_mode")
        selected = Object.get(d, "selected_route_name")
        d = d |> Object.delete("routing_mode") |> Object.delete("selected_route_name")

        d =
          Object.put(
            d,
            "selection",
            PyJSON.object(mode: mode, manual_route_name: if(mode == "manual", do: selected))
          )

        if mode == "auto" and selected != nil and
             not Object.has_key?(d, "last_selected_route_name"),
           do: Object.put(d, "last_selected_route_name", selected),
           else: d
      else
        d
      end

    coerce_llm(d, loc)
  end

  # OpenHandsAgentProfile._reject_removed_tool_switches.
  def before_model("OpenHandsAgentProfile", %Object{} = data, loc, _ctx) do
    if Enum.any?(@removed_switches, &Object.has_key?(data, &1)),
      do:
        Model.value_error(loc, "Retired tool switches were removed; select tools instead.", data),
      else: {:ok, data}
  end

  # Agent._add_security_prompt_as_default, then
  # AgentBase._validate_system_prompt_fields (a subclass's before-validator
  # runs first).
  def before_model("Agent", %Object{} = data, loc, ctx) do
    kwargs =
      case Object.get(data, "system_prompt_kwargs") do
        %Object{} = kwargs -> kwargs
        _ -> %Object{}
      end

    kwargs =
      if Object.has_key?(kwargs, "llm_security_analyzer"),
        do: kwargs,
        else: Object.put(kwargs, "llm_security_analyzer", true)

    data |> Object.put("system_prompt_kwargs", kwargs) |> system_prompt_fields(loc, ctx)
  end

  def before_model("ACPAgent", %Object{} = data, loc, ctx),
    do: system_prompt_fields(data, loc, ctx)

  # ConversationState._drop_stored_mcp_servers_without_endpoint.
  def before_model("ConversationState", %Object{} = data, _loc, _ctx) do
    with %Object{} = agent <- Object.get(data, "agent"),
         %Object{} = mcp <- Object.get(agent, "mcp_config") do
      {dropped, kept} =
        Enum.split_with(mcp.pairs, fn {_name, server} ->
          match?(%Object{}, server) and not truthy?(Object.get(server, "command")) and
            not truthy?(Object.get(server, "url"))
        end)

      if dropped != [] do
        require Logger

        Logger.warning(
          "Dropping stored MCP server(s) with neither 'command' nor 'url': " <>
            (dropped |> Enum.map(&elem(&1, 0)) |> Enum.sort() |> Enum.join(", "))
        )
      end

      {:ok, Object.put(data, "agent", Object.put(agent, "mcp_config", %Object{pairs: kept}))}
    else
      _ -> {:ok, data}
    end
  end

  # MetricsSnapshot._saved_before_currencies (Metrics inherits it): before
  # the currency split, every persisted cost meant US dollars.
  def before_model(name, %Object{} = data, _loc, _ctx)
      when name in ["MetricsSnapshot", "Metrics"] do
    cost = Object.get(data, "accumulated_cost")

    if not Object.has_key?(data, "cost_by_currency") and is_number(cost) and cost > 0,
      do: {:ok, Object.put(data, "cost_by_currency", PyJSON.object(USD: cost))},
      else: {:ok, data}
  end

  # MCPTestRequest._normalize_native_server_transport: a server without a
  # `type` takes it from `transport`, else stdio when it has a command and
  # http otherwise. OAuth metadata at the top of the server is refused.
  def before_model("MCPTestRequest", %Object{} = data, loc, _ctx) do
    case Object.get(data, "server") do
      %Object{} = server ->
        cond do
          Object.has_key?(server, "authentication") ->
            Model.value_error(
              loc,
              "OAuth authentication metadata belongs under auth.authentication.",
              data
            )

          Object.has_key?(server, "type") ->
            {:ok, data}

          true ->
            transport =
              case Object.get(server, "transport") do
                nil -> if Object.has_key?(server, "command"), do: "stdio", else: "http"
                transport -> transport
              end

            server = server |> Object.delete("transport") |> Object.put("type", transport)
            {:ok, Object.put(data, "server", server)}
        end

      _ ->
        {:ok, data}
    end
  end

  # StartConversationRequest._normalize_agent_source.
  def before_model("StartConversationRequest", %Object{} = data, loc, ctx) do
    payload = %Object{
      pairs:
        Enum.reject(data.pairs, fn {k, v} -> v == nil and k in ["agent", "agent_settings"] end)
    }

    others = Enum.filter(["agent", "agent_settings"], &(Object.get(payload, &1) != nil))

    cond do
      Object.get(payload, "agent_profile_id") != nil and others != [] ->
        Model.value_error(
          loc,
          "`agent_profile_id` is mutually exclusive with " <>
            Enum.map_join(others, ", ", &"`#{&1}`"),
          data
        )

      Object.get(payload, "agent") != nil ->
        payload = Object.put(payload, "agent_settings", nil)

        case Object.get(payload, "agent") do
          %Object{} = agent ->
            agent =
              if not Object.has_key?(agent, "kind") and Object.has_key?(agent, "llm"),
                do: Object.put(agent, "kind", "Agent"),
                else: agent

            {:ok, Object.put(payload, "agent", agent)}

          _ ->
            {:ok, payload}
        end

      Object.get(payload, "agent_settings") != nil ->
        case Model.agent_settings(Object.get(payload, "agent_settings"), ctx, false, []) do
          {:ok, _value, []} ->
            {:ok, payload}

          {:error, _, errors} ->
            Model.value_error(
              loc,
              ActorBox.PyErrors.validation_error(@agent_settings_union, errors),
              data
            )

          {:value_error, message} ->
            Model.value_error(loc, message, data)
        end

      true ->
        {:ok, payload}
    end
  end

  # TextContent._handle_deprecated_fields: fields of older events dropped.
  def before_model("TextContent", %Object{} = data, _loc, _ctx),
    do: {:ok, Object.delete(data, "enable_truncation")}

  # Message._handle_deprecated_fields, then _coerce_content (None is [], a
  # string one TextContent).
  def before_model("Message", %Object{} = data, _loc, _ctx) do
    data =
      Enum.reduce(@message_deprecated, data, &Object.delete(&2, &1))

    data =
      case Object.fetch(data, "content") do
        {:ok, nil} ->
          Object.put(data, "content", [])

        {:ok, text} when is_binary(text) ->
          Object.put(data, "content", [PyJSON.object(text: text)])

        _ ->
          data
      end

    {:ok, data}
  end

  def before_model(_name, data, _loc, _ctx), do: {:ok, data}

  defp normalize_agent(data, loc, ctx) do
    case Object.get(data, "agent_settings") do
      %Object{} = agent ->
        case Model.agent_settings(agent, ctx, true, []) do
          {:ok, value, []} -> {:ok, Object.put(data, "agent_settings", value)}
          {:error, _, errors} -> throw({:nested, errors})
          {:value_error, message} -> Model.value_error(loc, message, data)
        end

      _ ->
        {:ok, data}
    end
  end

  defp normalize_conversation(data, loc) do
    case Object.get(data, "conversation_settings") do
      %Object{} = conversation ->
        case Migrations.conversation_settings(conversation) do
          {:ok, payload} ->
            {:ok,
             Object.put(
               data,
               "conversation_settings",
               Model.nested!("ConversationSettings", payload, %{})
             )}

          {:value_error, message} ->
            Model.value_error(loc, message, data)
        end

      _ ->
        {:ok, data}
    end
  end

  # _reject_removed_settings_input.
  defp reject_removed(data, loc) do
    removed = Enum.filter(@removed_switches, &Object.has_key?(data, &1))

    removed =
      if Object.get(data, "agent_kind") == "acp" and Object.has_key?(data, "llm"),
        do: ["llm" | removed],
        else: removed

    if removed == [],
      do: {:ok, data},
      else:
        Model.value_error(
          loc,
          "Removed agent settings: " <> Enum.join(Enum.sort(removed), ", "),
          data
        )
  end

  @openai_bases ["https://api.openai.com", "https://api.openai.com/"]

  # Errors name the input as given: Python works on a copy.
  defp coerce_llm(input, loc) do
    d = input
    model = Object.get(d, "model")

    if truthy?(model) do
      d =
        if Object.has_key?(d, "stream_idle_timeout"),
          do: d,
          else: Object.put(d, "stream_idle_timeout", Object.get(d, "timeout", 300))

      with {:ok, d} <- log_completions(d, input, loc) do
        d =
          if Object.has_key?(d, "log_completions_to_file"),
            do: Object.put(d, "log_completions", Object.get(d, "log_completions_to_file")),
            else: d

        unless is_binary(model) do
          throw(
            {:abort,
             {:exception, "AttributeError",
              "'#{py_type(model)}' object has no attribute 'startswith'"}}
          )
        end

        d =
          if String.starts_with?(model, "azure") and not truthy?(Object.get(d, "api_version")),
            do: Object.put(d, "api_version", "2024-12-01-preview"),
            else: d

        d =
          if String.starts_with?(model, "openai/") and Object.get(d, "base_url") in @openai_bases,
            do: Object.put(d, "base_url", nil),
            else: d

        {:ok, d}
      end
    else
      Model.value_error(loc, "model must be specified in LLM", input)
    end
  end

  defp log_completions(d, input, loc) do
    if Object.has_key?(d, "log_completions") do
      {old, d} = Object.pop(d, "log_completions")
      old = bool!(old)

      if Object.has_key?(d, "log_completions_to_file") do
        if bool!(Object.get(d, "log_completions_to_file")) != old,
          do:
            Model.value_error(
              loc,
              "Conflicting values for log_completions (deprecated) and log_completions_to_file: pass only log_completions_to_file.",
              input
            ),
          else: {:ok, d}
      else
        {:ok, Object.put(d, "log_completions_to_file", old)}
      end
    else
      {:ok, d}
    end
  end

  @doc false
  # TypeAdapter(bool).validate_python(value) inside a validator: its
  # ValidationError becomes the calling model's errors.
  def bool!(value) do
    case ActorBox.Lax.bool(value) do
      {:ok, b} -> b
      {:error, type, msg} -> throw({:nested, [%{type: type, loc: [], msg: msg, input: value}]})
    end
  end

  ## Model after-validators

  @doc false
  # LLM._restore_is_subscription: the private flag behind the computed
  # is_subscription is the truthiness of the input's is_subscription.
  def after_model("LLM", model, data, _loc, _ctx),
    do:
      ok(%{
        model
        | computed: %{"is_subscription" => truthy?(Object.get(data, "is_subscription"))}
      })

  # LLM's after-validator, then RouterLLM._validate_selected_route_names.
  def after_model("RouterLLM", model, data, loc, ctx) do
    {:ok, model} = after_model("LLM", model, data, loc, ctx)
    routes = Model.get(model, "llms_for_routing")
    manual = model |> Model.get("selection") |> Model.get("manual_route_name")
    last = Model.get(model, "last_selected_route_name")

    case Enum.find([manual, last], &(&1 != nil and not Object.has_key?(routes, &1))) do
      nil -> ok(model)
      name -> Model.value_error(loc, ActorBox.LLM.Router.unknown_route(routes, name), data)
    end
  end

  # ModelRouterSelection._validate_manual_route.
  def after_model("ModelRouterSelection", model, data, loc, _ctx) do
    case {Model.get(model, "mode"), Model.get(model, "manual_route_name")} do
      {"manual", nil} ->
        Model.value_error(loc, "manual_route_name is required in manual routing mode", data)

      {"auto", name} when name != nil ->
        Model.value_error(loc, "manual_route_name is only valid in manual routing mode", data)

      _ ->
        ok(model)
    end
  end

  # ConversationSettings._ref_for_ref_base.
  def after_model("ConversationSettings", model, data, loc, _ctx) do
    if Model.get(model, "worktree_base") == "ref" and Model.get(model, "worktree_base_ref") == nil,
      do: Model.value_error(loc, "Branching worktrees from a ref needs worktree_base_ref", data),
      else: ok(model)
  end

  # MCPServer._validate_server.
  def after_model("MCPServer", model, data, loc, _ctx) do
    transport = Model.get(model, "transport")
    command = Model.get(model, "command")
    url = Model.get(model, "url")
    headers = Model.get(model, "headers")

    cond do
      transport == "stdio" and not truthy?(command) ->
        Model.value_error(loc, "stdio MCP servers require 'command'", data)

      transport in ["http", "streamable-http", "sse"] and not truthy?(url) ->
        Model.value_error(loc, "remote MCP servers require 'url'", data)

      not truthy?(command) and not truthy?(url) ->
        Model.value_error(loc, "MCP servers require 'command' or 'url'", data)

      Model.get(model, "auth") != nil and headers != nil and
          Enum.any?(Object.keys(headers), &(String.downcase(&1) == "authorization")) ->
        Model.value_error(
          loc,
          "'auth' cannot be combined with an explicit top-level 'Authorization' header; use auth.strategy='header' instead.",
          data
        )

      true ->
        ok(model)
    end
  end

  # _RemoteMCPServerSpec._reject_ambiguous_auth.
  def after_model("_RemoteMCPServerSpec", model, data, loc, _ctx) do
    if Model.get(model, "auth") != nil and
         Enum.any?(
           Object.keys(Model.get(model, "headers")),
           &(String.downcase(&1) == "authorization")
         ),
       do:
         Model.value_error(
           loc,
           "'auth' cannot be combined with an explicit top-level 'Authorization' header; use auth.strategy='header' instead.",
           data
         ),
       else: ok(model)
  end

  # MCPTestRequest._strip_name: a blank name is the default one.
  # HookDefinition._validate_type_fields.
  def after_model("HookDefinition", model, data, loc, _ctx) do
    type = Model.get(model, "type")
    command = Model.get(model, "command")
    prompt = Model.get(model, "prompt")
    async = Model.get(model, "async_")

    message =
      cond do
        type == "command" and command == "" ->
          "'command' is required when type is 'command'"

        type == "prompt" and prompt in [nil, ""] ->
          "'prompt' is required when type is 'prompt'"

        type == "prompt" and command != "" ->
          "'command' must not be set when type is 'prompt'"

        type == "prompt" and async ->
          "'async' is not supported for prompt hooks"

        type == "agent" and command != "" ->
          "'command' must not be set when type is 'agent'; use 'system_prompt' instead"

        type == "agent" and async ->
          "'async' is not supported for agent hooks"

        true ->
          nil
      end

    if message, do: Model.value_error(loc, message, data), else: ok(model)
  end

  # AskUserAction._recommended_exists (the coordinator's variant too).
  def after_model(name, model, data, loc, _ctx)
      when name in ["AskUserAction", "AskUserForConversationAction"] do
    recommended = Model.get(model, "recommended")
    count = length(Model.get(model, "options"))

    if recommended != nil and recommended >= count,
      do:
        Model.value_error(
          loc,
          "recommended is #{recommended}, but there are only #{count} options (counted from 0).",
          data
        ),
      else: ok(model)
  end

  def after_model("MCPTestRequest", model, _data, _loc, _ctx) do
    name = model |> Model.get("name") |> py_strip()
    ok(Model.put(model, "name", if(name == "", do: "test-server", else: name)))
  end

  # MetaProfile.validate_routing_mode.
  def after_model("MetaProfile", model, data, loc, _ctx) do
    template = Model.get(model, "prompt_template")

    cond do
      template == nil ->
        ok(model)

      not Regex.match?(~r/{{\s*instance_text\s*}}/u, template) ->
        Model.value_error(
          loc,
          "Direct-routing meta-profiles must include {{ instance_text }} in prompt_template.",
          data
        )

      Model.get(model, "classes") != [] ->
        Model.value_error(loc, "Direct-routing meta-profiles cannot also define classes.", data)

      true ->
        ok(model)
    end
  end

  # AgentContext._load_auto_skills, the part that needs no skill loading:
  # disabled_skills drops skills by name. Loading user and public skills
  # (load_user_skills, load_public_skills) is not ported; their skills are
  # not added.
  def after_model("AgentContext", model, _data, _loc, _ctx) do
    case Model.get(model, "disabled_skills") do
      [] ->
        ok(model)

      disabled ->
        skills = Enum.reject(Model.get(model, "skills"), &(Model.get(&1, "name") in disabled))
        ok(Model.put(model, "skills", skills))
    end
  end

  # ProviderConnectionUpdateRequest._reject_null_required_fields: only
  # base_url may be sent as null.
  def after_model("ProviderConnectionUpdateRequest", model, %Object{} = data, loc, _ctx) do
    case Enum.find(~w(display_name provider), &(Object.fetch(data, &1) == {:ok, nil})) do
      nil -> ok(model)
      field -> Model.value_error(loc, "#{field} cannot be set to null", data)
    end
  end

  # OpenHandsAgentProfile._normalize_available_llm_profile_refs: the
  # default route first, duplicates dropped.
  def after_model("OpenHandsAgentProfile", model, _data, _loc, _ctx) do
    case Model.get(model, "available_llm_profile_refs") do
      refs when is_list(refs) ->
        default = Model.get(model, "llm_profile_ref")
        ok(Model.put(model, "available_llm_profile_refs", Enum.uniq([default | refs])))

      _ ->
        ok(model)
    end
  end

  # ACPAgent.model_post_init: the sentinel LLM carries the ACP model's name.
  def after_model("ACPAgent", model, _data, _loc, _ctx) do
    case Model.get(model, "acp_model") do
      model_name when model_name in [nil, ""] ->
        ok(model)

      model_name ->
        ok(Model.put(model, "llm", Model.put(Model.get(model, "llm"), "model", model_name)))
    end
  end

  # Metrics.initialize_accumulated_token_usage.
  def after_model("Metrics", model, _data, _loc, _ctx) do
    if Model.get(model, "accumulated_token_usage") == nil do
      usage =
        Model.nested!(
          "TokenUsage",
          PyJSON.object(
            model: Model.get(model, "model_name"),
            prompt_tokens: 0,
            completion_tokens: 0,
            cache_read_tokens: 0,
            cache_write_tokens: 0,
            reasoning_tokens: 0,
            context_window: 0,
            response_id: ""
          ),
          %{}
        )

      ok(Model.put(model, "accumulated_token_usage", usage))
    else
      ok(model)
    end
  end

  # LLMSummarizingCondenser.validate_keep_first_vs_max_size, then
  # _disable_streaming_for_summary (a subscription LLM requires streaming).
  def after_model("LLMSummarizingCondenser", model, data, loc, _ctx) do
    llm = Model.get(model, "llm")

    cond do
      div(Model.get(model, "max_size"), 2) - Model.get(model, "keep_first") - 1 <= 0 ->
        Model.value_error(
          loc,
          "keep_first must be less than max_size // 2 to leave room for condensation",
          data
        )

      Model.get(llm, "stream") == true and not llm.computed["is_subscription"] ->
        ok(Model.put(model, "llm", Model.put(llm, "stream", false)))

      true ->
        ok(model)
    end
  end

  # GraySwanAnalyzer.validate_thresholds.
  def after_model("GraySwanAnalyzer", model, data, loc, _ctx) do
    low = Model.get(model, "low_threshold")
    medium = Model.get(model, "medium_threshold")

    if low >= medium,
      do:
        Model.value_error(
          loc,
          "low_threshold (#{py_str(low)}) must be less than medium_threshold (#{py_str(medium)})",
          data
        ),
      else: ok(model)
  end

  # AgentLaunchAdditions._selected_llm_aliases_agree.
  def after_model("AgentLaunchAdditions", model, data, loc, _ctx) do
    selected = Model.get(model, "selected_llm_profile_ref")
    ref = Model.get(model, "llm_profile_ref")

    if selected != nil and ref != nil and selected != ref,
      do:
        Model.value_error(
          loc,
          "selected_llm_profile_ref and llm_profile_ref must match when both are set",
          data
        ),
      else: ok(model)
  end

  # ConversationWorktreeOptions._ref_for_ref_base.
  def after_model("ConversationWorktreeOptions", model, data, loc, _ctx) do
    if Model.get(model, "base") == "ref" and Model.get(model, "ref") == nil,
      do: Model.value_error(loc, "A `ref` base needs a `ref`", data),
      else: ok(model)
  end

  # StartConversationRequest._require_agent.
  def after_model("StartConversationRequest", model, data, loc, _ctx) do
    has_profile = Model.get(model, "agent_profile_id") != nil
    additions = Model.get(model, "agent_launch_additions")

    cond do
      not has_profile and Model.get(model, "agent") == nil and
          Model.get(model, "agent_settings") == nil ->
        Model.value_error(
          loc,
          "One of `agent`, `agent_settings`, or `agent_profile_id` must be provided",
          data
        )

      additions != nil and not has_profile and
          truthy?(
            Model.get(additions, "selected_llm_profile_ref") ||
                Model.get(additions, "llm_profile_ref")
          ) ->
        Model.value_error(
          loc,
          "`agent_launch_additions.selected_llm_profile_ref` requires `agent_profile_id`",
          data
        )

      additions != nil and not has_profile and
          truthy?(Model.get(additions, "selected_reasoning_effort")) ->
        Model.value_error(
          loc,
          "`agent_launch_additions.selected_reasoning_effort` requires `agent_profile_id`",
          data
        )

      true ->
        ok(model)
    end
  end

  # ConversationErrorEvent.classify: unclassified runs classify_error over
  # the code and detail (older saved events have no classification).
  def after_model("ConversationErrorEvent", model, _data, _loc, _ctx) do
    if Model.get(model, "classification") == nil do
      {kind, retryable, action} =
        ActorBox.Conversations.ErrorClassification.classify(
          Model.get(model, "code"),
          Model.get(model, "detail")
        )

      {:ok, classification} =
        Model.validate(
          "ErrorClassification",
          PyJSON.object(kind: kind, retryable: retryable, user_action: action)
        )

      ok(Model.put(model, "classification", classification))
    else
      ok(model)
    end
  end

  # AgentErrorEvent.classify: unclassified is UNKNOWN, not retryable.
  def after_model("AgentErrorEvent", model, _data, _loc, _ctx) do
    if Model.get(model, "classification") == nil do
      {:ok, unknown} =
        Model.validate("ErrorClassification", PyJSON.object(kind: "unknown", retryable: false))

      ok(Model.put(model, "classification", unknown))
    else
      ok(model)
    end
  end

  # Skill's model validators, in ActorBox.Skills.Skill.
  def after_model("Skill", model, _data, _loc, _ctx), do: ActorBox.Skills.Skill.after_model(model)

  def after_model(_name, model, _data, _loc, _ctx), do: ok(model)

  ## Field validators

  @doc false
  # Tool.validate_params (mode="before"): None becomes {}.
  def before_field("Tool", "params", nil, _loc), do: {:ok, %Object{}}

  # UpdateSecretsRequest.convert_string_secrets: a plain string, or a dict
  # with `value` and no `kind`, becomes a StaticSecret.
  def before_field("UpdateSecretsRequest", "secrets", %Object{pairs: pairs}, _loc) do
    {:ok,
     %Object{
       pairs:
         Enum.map(pairs, fn
           {k, v} when is_binary(v) ->
             {k, PyJSON.object(kind: "StaticSecret", value: v)}

           {k, %Object{} = v} ->
             if Object.has_key?(v, "value") and not Object.has_key?(v, "kind"),
               do: {k, PyJSON.object(kind: "StaticSecret", value: Object.get(v, "value"))},
               else: {k, v}

           other ->
             other
         end)
     }}
  end

  # ConversationTags: _validate_tags (`ConversationTags | None` keeps None).
  def before_field(model, "tags", nil, _loc)
      when model in ["UpdateConversationRequest", "ForkConversationRequest"],
      do: {:ok, nil}

  def before_field(model, "tags", nil, _loc) when model in @tagged, do: {:ok, %Object{}}

  def before_field(model, "tags", %Object{pairs: pairs} = value, loc) when model in @tagged do
    Enum.find_value(pairs, {:ok, value}, fn {key, tag} ->
      cond do
        not Regex.match?(~r/\A[a-z0-9]+\z/, key) ->
          Model.value_error(
            loc,
            "Tag key '#{key}' is invalid: keys must be lowercase alphanumeric only",
            value
          )

        # len() counts code points, not graphemes.
        is_binary(tag) and length(String.codepoints(tag)) > 256 ->
          Model.value_error(
            loc,
            "Tag value for '#{key}' exceeds maximum length of 256 characters",
            value
          )

        true ->
          nil
      end
    end)
  end

  # ConversationObservabilityMetadata: _validate_observability_metadata.
  def before_field(model, "observability_metadata", value, loc) when model in @observed do
    case value do
      nil ->
        {:ok, %Object{}}

      %Object{pairs: pairs} ->
        Enum.find_value(pairs, {:ok, value}, fn {key, item} ->
          cond do
            key == "" ->
              Model.value_error(
                loc,
                "Observability metadata keys must be non-empty strings",
                value
              )

            trace_value?(item) ->
              nil

            true ->
              Model.value_error(
                loc,
                "Observability metadata value for '#{key}' must be a scalar or a homogeneous sequence of strings, booleans, integers, or floats (mixed numeric types such as [1, 1.5] are not supported by OpenTelemetry)",
                value
              )
          end
        end)

      _ ->
        Model.value_error(loc, "Observability metadata must be a dictionary", value)
    end
  end

  # ConversationObservabilityTags: _validate_observability_tags.
  def before_field(model, "observability_tags", value, loc) when model in @observed do
    cond do
      value == nil ->
        {:ok, []}

      not is_list(value) ->
        Model.value_error(loc, "Observability tags must be a list", value)

      Enum.all?(value, &(is_binary(&1) and &1 != "")) ->
        {:ok, value}

      true ->
        Model.value_error(loc, "Observability tags must be non-empty strings", value)
    end
  end

  # ConversationObservabilitySpanName: _validate_observability_span_name.
  def before_field(model, "observability_span_name", value, loc) when model in @observed do
    cond do
      value == nil ->
        {:ok, "conversation"}

      not is_binary(value) or value == "" ->
        Model.value_error(loc, "Observability span name must be a non-empty string", value)

      length(String.codepoints(value)) > 128 ->
        Model.value_error(
          loc,
          "Observability span name exceeds maximum length of 128 characters",
          value
        )

      not Regex.match?(@span_name, value) ->
        Model.value_error(
          loc,
          "Observability span name may only contain letters, numbers, dots, underscores, colons, slashes, and hyphens",
          value
        )

      true ->
        {:ok, value}
    end
  end

  # Skill._parse_allowed_tools, _convert_metadata_values and
  # _validate_mcp_tools, in ActorBox.Skills.Skill.
  def before_field("Skill", field, value, _loc)
      when field in ~w(allowed_tools metadata mcp_tools),
      do: ActorBox.Skills.Skill.before_field(field, value)

  def before_field(_model, _field, value, _loc), do: {:ok, value}

  defp trace_value?(v) when is_binary(v) or is_boolean(v) or is_number(v), do: true

  defp trace_value?(list) when is_list(list) do
    Enum.all?(list, &is_binary/1) or Enum.all?(list, &is_boolean/1) or
      Enum.all?(list, &is_integer/1) or Enum.all?(list, &is_float/1)
  end

  defp trace_value?(_), do: false

  @doc false
  # Tool.validate_name.
  # LookupSecret._normalize_url: a URL with no scheme or host is joined to
  # OH_INTERNAL_SERVER_URL (the serving address), else http://127.0.0.1:8000.
  def after_field("LookupSecret", "url", url, _input, _loc) when is_binary(url) do
    parsed = URI.parse(url)

    if parsed.scheme || parsed.host do
      ok(url)
    else
      base = System.get_env("OH_INTERNAL_SERVER_URL") || "http://127.0.0.1:8000"
      ok(base |> String.trim_trailing("/") |> Kernel.<>("/") |> URI.merge(url) |> to_string())
    end
  end

  # NewProjectCoordinator._local_runtime_only.
  def after_field("NewProjectCoordinator", "conversation_runtime", value, input, loc)
      when value not in [nil, "local"],
      do: Model.value_error(loc, "This server only runs local conversations", input)

  # RouterLLM.validate_llms_not_empty.
  def after_field("RouterLLM", "llms_for_routing", %Object{pairs: []}, input, loc),
    do:
      Model.value_error(
        loc,
        "llms_for_routing cannot be empty - at least one LLM must be provided",
        input
      )

  def after_field("Tool", "name", value, input, loc) do
    if blank?(value),
      do: Model.value_error(loc, "Tool name cannot be empty", input),
      else: ok(value)
  end

  # AgentContext._validate_skills.
  def after_field("AgentContext", "skills", skills, input, loc) do
    names = Enum.map(skills, &Model.get(&1, "name"))

    case names -- Enum.uniq(names) do
      [] ->
        ok(skills)

      [dup | _] ->
        Model.value_error(
          loc,
          "Duplicate skill name found: #{first_duplicate(names, dup)}",
          input
        )
    end
  end

  # AgentResetCondenserSettings._validate_warning_thresholds
  # (validate_warning_thresholds).
  def after_field("AgentResetCondenserSettings", "warning_thresholds", values, input, loc) do
    cond do
      Enum.any?(values, &(not in_unit?(&1))) ->
        Model.value_error(loc, "Warning thresholds must be in (0, 1].", input)

      values |> Enum.zip(Enum.drop(values, 1)) |> Enum.any?(fn {a, b} -> not (b > a) end) ->
        Model.value_error(loc, "Warning thresholds must be strictly ascending.", input)

      true ->
        ok(values)
    end
  end

  # MCPOAuthAuthCredential._drop_empty_state.
  def after_field("MCPOAuthAuthCredential", "state", state, _input, _loc),
    do: ok(if(state != nil and oauth_state_values?(state), do: state, else: nil))

  # MarketplaceRegistration._validate_repo_path (MarketplaceSourceSettings
  # inherits it).
  def after_field(model, "repo_path", value, input, loc)
      when model in ["MarketplaceRegistration", "MarketplaceSourceSettings"] and value != nil do
    parts = String.split(value, "/", trim: true)

    cond do
      value == "" ->
        Model.value_error(loc, "repo_path must not be empty", input)

      String.contains?(value, "\\") ->
        Model.value_error(loc, "repo_path must use '/' separators", input)

      String.starts_with?(value, "/") or windows_drive?(value) ->
        Model.value_error(loc, "repo_path must be relative, not absolute", input)

      ".." in parts ->
        Model.value_error(loc, "repo_path cannot contain '..' path traversal", input)

      true ->
        ok(value)
    end
  end

  # PluginSource.validate_repo_path.
  def after_field("PluginSource", "repo_path", value, input, loc) when value != nil do
    cond do
      String.starts_with?(value, "/") ->
        Model.value_error(loc, "repo_path must be relative, not absolute", input)

      ".." in String.split(value, "/") ->
        Model.value_error(
          loc,
          "repo_path cannot contain '..' (parent directory traversal)",
          input
        )

      true ->
        ok(value)
    end
  end

  # ACPFileSecretSpec._validate_filename and _validate_subdir.
  def after_field("ACPFileSecretSpec", "filename", value, input, loc) do
    if String.contains?(value, ["/", "\\"]) or value in [".", ".."],
      do: Model.value_error(loc, "filename must be a bare basename, not a path", input),
      else: ok(value)
  end

  def after_field("ACPFileSecretSpec", "subdir", value, input, loc) do
    if String.starts_with?(value, "/") or ".." in String.split(value, "/") or
         py_strip(value) in ["", "."],
       do:
         Model.value_error(
           loc,
           "subdir must be a non-empty relative path without '.'/'..' segments",
           input
         ),
       else: ok(value)
  end

  # Field(min_length=1) on `list[str] | Literal["all"] | None`: checked on
  # the union's result.
  def after_field("OpenHandsAgentProfile", "available_llm_profile_refs", [], input, loc),
    do:
      Model.fail(
        "too_short",
        loc,
        "Value should have at least 1 item after validation, not 0",
        input,
        PyJSON.object(field_type: "Value", min_length: 1, actual_length: 0)
      )

  # OpenHandsAgentProfile._canonicalize_tools: reject_builtin_params, then
  # merge_duplicate_tools.
  def after_field("OpenHandsAgentProfile", "tools", tools, input, loc) when is_list(tools) do
    with_params = Model.constants()["builtin_tools_with_params"]
    builtins = Model.constants()["builtin_tools"].pairs

    rejected =
      Enum.find(tools, fn tool ->
        class =
          case List.keyfind(builtins, Model.get(tool, "name"), 0) ||
                 Enum.find(builtins, fn {_, name} -> name == Model.get(tool, "name") end) do
            {class, _} -> class
            nil -> nil
          end

        params = Model.get(tool, "params")

        class != nil and class not in with_params and
          Object.keys(params) -- ["response_schema"] != []
      end)

    if rejected do
      Model.value_error(
        loc,
        "Tool #{py_repr(Model.get(rejected, "name"))} does not accept parameters",
        input
      )
    else
      ok(merge_duplicate_tools(tools))
    end
  end

  # AgentBase._drop_retired_enable_browser.
  def after_field(model, "system_prompt_kwargs", %Object{} = value, _input, _loc)
      when model in ["Agent", "ACPAgent"],
      do: ok(Object.delete(value, "enable_browser"))

  # ACPAgent._drop_project_skills.
  def after_field("ACPAgent", "agent_context", %Model{} = context, _input, _loc) do
    if Model.get(context, "load_project_skills"),
      do: ok(Model.put(context, "load_project_skills", false)),
      else: ok(context)
  end

  # Cost.validate_cost.
  def after_field("Cost", "cost", value, input, loc) when value < 0,
    do: Model.value_error(loc, "Cost cannot be negative", input)

  # ResponseLatency.validate_latency.
  def after_field("ResponseLatency", "latency", value, _input, _loc), do: ok(max(0.0, value))

  # ConfirmRisky.validate_threshold.
  def after_field("ConfirmRisky", "threshold", "UNKNOWN", input, loc),
    do: Model.value_error(loc, "Threshold cannot be UNKNOWN", input)

  # ClientToolSpec._validate_object_schema.
  def after_field("ClientToolSpec", "parameters", %Object{} = value, input, loc) do
    case Object.get(value, "type") do
      "object" ->
        ok(value)

      type ->
        Model.value_error(
          loc,
          "ClientToolSpec.parameters must be an object JSON Schema (got type=#{py_repr(type)}). Example: {\"type\": \"object\", \"properties\": {...}}",
          input
        )
    end
  end

  # ToolShieldLLMSecurityAnalyzer._history_window_positive.
  def after_field("ToolShieldLLMSecurityAnalyzer", "history_window", value, input, loc)
      when value < 1,
      do:
        Model.value_error(
          loc,
          "history_window must be >= 1, got #{value}. Use 1 to disable history while keeping the analyzer functional.",
          input
        )

  # UpdateConversationRequest._reject_blank_title.
  def after_field("UpdateConversationRequest", "title", value, input, loc)
      when is_binary(value) do
    if blank?(value),
      do: Model.value_error(loc, "title must not be blank", input),
      else: ok(value)
  end

  def after_field(_model, _field, value, _input, _loc), do: ok(value)

  @doc "`merge_duplicate_tools`: one spec per canonical name, the first with params kept."
  def merge_duplicate_tools(tools) do
    tools
    |> Enum.reduce([], fn tool, acc ->
      name = Migrations.canonical_tool_name(Model.get(tool, "name"))
      params = Model.get(tool, "params")

      case List.keyfind(acc, name, 0) do
        nil ->
          acc ++ [{name, Model.put(tool, "name", name)}]

        {_, kept} ->
          if truthy?(params) and not truthy?(Model.get(kept, "params")),
            do: List.keyreplace(acc, name, 0, {name, Model.put(tool, "name", name)}),
            else: acc
      end
    end)
    |> Enum.map(&elem(&1, 1))
  end

  defp first_duplicate(names, _dup) do
    Enum.reduce_while(names, MapSet.new(), fn name, seen ->
      if MapSet.member?(seen, name), do: {:halt, name}, else: {:cont, MapSet.put(seen, name)}
    end)
  end

  defp in_unit?(v) when is_number(v), do: v > 0.0 and v <= 1.0
  defp in_unit?(_), do: false

  # PureWindowsPath(value).drive: "C:..." or a UNC "//host/share" prefix.
  defp windows_drive?(value),
    do: value =~ ~r/\A[A-Za-z]:/ or value =~ ~r"\A[\\\\/]{2}[^\\\\/]+[\\\\/][^\\\\/]+"

  @doc false
  # MCPOAuthState.has_values: whether to_plain_dict() is non-empty.
  def oauth_state_values?(state), do: oauth_plain(state) != %Object{}

  @doc false
  # MCPOAuthState._to_storage_dict with plaintext secrets: tokens (when an
  # access token is set) and client info dumped without None, default or
  # empty values, then the expiry.
  def oauth_plain(state) do
    tokens = Model.get(state, "tokens")
    client_info = Model.get(state, "client_info")
    expires = Model.get(state, "token_expires_at")

    pairs =
      [
        if(tokens != nil and Model.get(tokens, "access_token") != nil,
          do: {"tokens", nonempty(tokens)}
        ),
        if(client_info != nil, do: {"client_info", nonempty(client_info)}),
        if(expires != nil, do: {"token_expires_at", expires})
      ]
      |> Enum.reject(fn pair -> pair == nil or elem(pair, 1) == nil end)

    %Object{pairs: pairs}
  end

  defp nonempty(model) do
    %Object{pairs: pairs} = Model.dump(model, :plaintext)

    case Enum.reject(pairs, fn {_, v} -> v == nil end) do
      [] -> nil
      pairs -> %Object{pairs: pairs}
    end
  end

  # AgentBase._validate_system_prompt_fields: an `llm` with
  # `llms_for_routing` is validated as a RouterLLM (`model_validate_router`;
  # only the base router is ported).
  defp system_prompt_fields(data, loc, ctx) do
    data =
      if Object.fetch(data, "security_policy_filename") == {:ok, nil},
        do: Object.put(data, "security_policy_filename", ""),
        else: data

    with {:ok, data} <- router_llm(data, loc, ctx) do
      system_prompt_checks(data, loc)
    end
  end

  defp router_llm(data, loc, ctx) do
    case Object.get(data, "llm") do
      %Object{} = llm ->
        if Object.has_key?(llm, "llms_for_routing") do
          case Object.get(llm, "router_name") do
            "base_router" ->
              # A ValidationError raised in the validator: its errors at
              # the agent's location, as pydantic reports them.
              with {:ok, router, _} <- Model.nested("RouterLLM", llm, loc, ctx) do
                {:ok, Object.put(data, "llm", router)}
              end

            name ->
              Model.value_error(
                loc,
                "Unknown RouterLLM router_name #{py_repr(name)}; known: base_router",
                data
              )
          end
        else
          {:ok, data}
        end

      _ ->
        {:ok, data}
    end
  end

  defp system_prompt_checks(data, loc) do
    inline? = Object.get(data, "system_prompt") != nil

    custom? =
      Object.has_key?(data, "system_prompt_filename") and
        Object.get(data, "system_prompt_filename") != "system_prompt.j2"

    if inline? and custom?,
      do:
        Model.value_error(
          loc,
          "Cannot set both 'system_prompt' and a non-default 'system_prompt_filename'. Use one or the other.",
          data
        ),
      else: {:ok, data}
  end

  defp ok(value), do: {:ok, value}

  ## Python semantics

  @doc "Python truthiness of a decoded JSON value."
  def truthy?(nil), do: false
  def truthy?(false), do: false
  def truthy?(0), do: false
  def truthy?(+0.0), do: false
  def truthy?(-0.0), do: false
  def truthy?(""), do: false
  def truthy?([]), do: false
  def truthy?(%Object{pairs: []}), do: false
  def truthy?(_), do: true

  @py_space [?\t, ?\n, ?\v, ?\f, ?\r, 0x1C, 0x1D, 0x1E, 0x1F, ?\s, 0x85, 0xA0, 0x1680] ++
              Enum.to_list(0x2000..0x200A) ++ [0x2028, 0x2029, 0x202F, 0x205F, 0x3000]

  @doc "`not s or not s.strip()`."
  def blank?(s) when is_binary(s), do: py_strip(s) == ""

  @doc "`s.strip()`."
  def py_strip(s) do
    s
    |> String.to_charlist()
    |> Enum.drop_while(&(&1 in @py_space))
    |> Enum.reverse()
    |> Enum.drop_while(&(&1 in @py_space))
    |> Enum.reverse()
    |> List.to_string()
  end

  @doc "Python's type name for a decoded JSON value."
  def py_type(v) when is_binary(v), do: "str"
  def py_type(v) when is_boolean(v), do: "bool"
  def py_type(nil), do: "NoneType"
  def py_type(v) when is_integer(v), do: "int"
  def py_type(v) when is_float(v) or v in [:nan, :inf, :neg_inf], do: "float"
  def py_type(v) when is_list(v), do: "list"
  def py_type(%Object{}), do: "dict"
  def py_type(%Model{name: name}), do: name

  @doc "Python's `repr` of a decoded JSON value."
  def py_repr(s) when is_binary(s) do
    quote = if String.contains?(s, "'") and not String.contains?(s, "\""), do: ?", else: ?'
    body = for <<c::utf8 <- s>>, into: "", do: repr_char(c, quote)
    <<quote>> <> body <> <<quote>>
  end

  def py_repr(list) when is_list(list), do: "[" <> Enum.map_join(list, ", ", &py_repr/1) <> "]"

  def py_repr(%Object{pairs: pairs}),
    do:
      "{" <> Enum.map_join(pairs, ", ", fn {k, v} -> py_repr(k) <> ": " <> py_repr(v) end) <> "}"

  def py_repr(other), do: py_str(other)

  @doc "Python's `str` of a non-string decoded JSON value."
  def py_str(true), do: "True"
  def py_str(false), do: "False"
  def py_str(nil), do: "None"
  def py_str(i) when is_integer(i), do: Integer.to_string(i)
  def py_str(f) when is_float(f) or f in [:nan, :inf, :neg_inf], do: PyJSON.float_repr(f)
  def py_str(s) when is_binary(s), do: s
  def py_str(other), do: py_repr(other)

  defp repr_char(?\\, _), do: "\\\\"
  defp repr_char(?\n, _), do: "\\n"
  defp repr_char(?\r, _), do: "\\r"
  defp repr_char(?\t, _), do: "\\t"
  defp repr_char(q, q), do: <<?\\, q>>

  defp repr_char(c, _) do
    cond do
      printable?(c) -> <<c::utf8>>
      c < 0x100 -> "\\x" <> hex(c, 2)
      c < 0x10000 -> "\\u" <> hex(c, 4)
      true -> "\\U" <> hex(c, 8)
    end
  end

  # str.isprintable(), from Python's own table
  # (`scripts/fixtures/gen_nonprintable.py`): the ranges it rejects,
  # searched by halves.
  @nonprintable_source "priv/python/nonprintable.json"
  @external_resource @nonprintable_source
  @nonprintable @nonprintable_source
                |> File.read!()
                |> JSON.decode!()
                |> Map.fetch!("ranges")
                |> Enum.map(&List.to_tuple/1)
                |> List.to_tuple()

  @doc false
  def printable?(c) when c in 0x20..0x7E, do: true
  def printable?(c), do: not blocked?(c, 0, tuple_size(@nonprintable) - 1)

  defp blocked?(_c, low, high) when low > high, do: false

  defp blocked?(c, low, high) do
    mid = div(low + high, 2)
    {first, last} = elem(@nonprintable, mid)

    cond do
      c < first -> blocked?(c, low, mid - 1)
      c > last -> blocked?(c, mid + 1, high)
      true -> true
    end
  end

  defp hex(c, n),
    do: c |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(n, "0")

  @hook_events ~w(pre_tool_use post_tool_use user_prompt_submit session_start session_end stop)

  defp unwrap_hooks(data, loc) do
    if Object.has_key?(data, "hooks") do
      if length(data.pairs) != 1 do
        require Logger

        Logger.warning(
          ~s(HookConfig legacy wrapper format should be {"hooks": {...}}. Extra top-level keys will be ignored.)
        )
      end

      case Object.get(data, "hooks") do
        %Object{} = inner ->
          {:ok, inner}

        other ->
          Model.value_error(
            loc,
            ~s(HookConfig legacy wrapper must be an object, e.g. {"hooks": {"PreToolUse": [...]}}; got ) <>
              py_type_name(other),
            data
          )
      end
    else
      {:ok, data}
    end
  end

  defp normalize_hook_keys(data, loc) do
    result =
      Enum.reduce_while(data.pairs, {[], MapSet.new()}, fn {key, value}, {pairs, seen} ->
        snake = pascal_to_snake(key)

        cond do
          snake != key and snake not in @hook_events ->
            {:halt,
             {:error,
              "Unknown event type '#{key}'. Valid types: " <>
                Enum.join(Enum.sort(@hook_events), ", ")}}

          MapSet.member?(seen, snake) ->
            {:halt,
             {:error,
              "Duplicate hook event: both '#{key}' and its snake_case equivalent '#{snake}' were provided"}}

          true ->
            {:cont, {pairs ++ [{snake, value}], MapSet.put(seen, snake)}}
        end
      end)

    case result do
      {:error, message} -> Model.value_error(loc, message, data)
      {pairs, _} -> {:ok, %Object{pairs: pairs}}
    end
  end

  # _pascal_to_snake: re.sub(r"(?<!^)(?=[A-Z])", "_", name).lower().
  defp pascal_to_snake(name) do
    name |> String.replace(~r/(?<!^)(?=[A-Z])/, "_") |> String.downcase()
  end

  defp py_type_name(value) do
    cond do
      is_list(value) -> "list"
      is_binary(value) -> "str"
      is_boolean(value) -> "bool"
      is_integer(value) -> "int"
      is_float(value) -> "float"
      value == nil -> "NoneType"
      true -> "object"
    end
  end
end
