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

  # LLM._coerce_inputs (LLM._capture_serialized_is_subscription is read back
  # in the after hook, from the same input).
  def before_model("LLM", %Object{} = data, loc, _ctx), do: coerce_llm(data, loc)

  # OpenHandsAgentProfile._reject_removed_tool_switches.
  def before_model("OpenHandsAgentProfile", %Object{} = data, loc, _ctx) do
    if Enum.any?(@removed_switches, &Object.has_key?(data, &1)),
      do:
        Model.value_error(loc, "Retired tool switches were removed; select tools instead.", data),
      else: {:ok, data}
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

  def after_model(_name, model, _data, _loc, _ctx), do: ok(model)

  ## Field validators

  @doc false
  # Tool.validate_params (mode="before"): None becomes {}.
  def before_field("Tool", "params", nil, _loc), do: {:ok, %Object{}}
  def before_field(_model, _field, value, _loc), do: {:ok, value}

  @doc false
  # Tool.validate_name.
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
  defp repr_char(c, _) when c < 0x20 or c == 0x7F, do: "\\x" <> hex(c, 2)
  defp repr_char(c, _) when c in 0x80..0xA0 or c == 0xAD, do: "\\x" <> hex(c, 2)
  defp repr_char(c, _) when c in [0x2028, 0x2029] or c in 0xD800..0xDFFF, do: "\\u" <> hex(c, 4)
  defp repr_char(c, _), do: <<c::utf8>>

  defp hex(c, n),
    do: c |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(n, "0")
end
