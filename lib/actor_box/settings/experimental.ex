defmodule ActorBox.Settings.Experimental do
  @moduledoc """
  The user's experimental features (`experimental_features.py` and
  `experimental_features_router.py`): yes/no switches stored in
  `settings.json` `experimental_features`, each off until turned on.
  Unknown keys are refused, so `@features` is the whole set, in Python's
  order.

  Python reads the switches through a cache keyed on the file's
  modification time and size; actor-box reads the file on each call, which
  gives the same answers. Turning `inbox` on would start following live
  conversations; there are none to follow until conversations are ported.
  """

  alias ActorBox.{Body, Cipher, Config, PyJSON}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.{Model, Store}

  @features [
    {"ask_user", "Decision cards",
     "When a choice is yours to make, the agent can ask you one question with a few options and a recommendation, shown as a card you answer in one tap or in your own words. Applies to conversations started after you turn it on."},
    {"message_edits", "Message edits",
     "The agent can edit its earlier messages when they got answered or became wrong: it strikes the outdated part and adds a short note, and the message shows as edited. Applies to conversations started after you turn it on."},
    {"factories", "Factories",
     "Shows Factories in the sidebar: named groups of automations that together run a software development process. Needs an automation service that supports factories."},
    {"projects", "Projects",
     "Group conversations into projects: a coordinator conversation hands work to other conversations, hears back from them, and keeps project files and memory. Turned off, the projects API is unavailable and project tools refuse to run; existing projects are kept."},
    {"inbox", "Inbox",
     "Groups your conversations by what they need from you: Needs you, Working, Idle and Resolved. After each turn, the resolution judge model reads the agent's last reply to tell whether it waits on you or is done: one extra model call per turn. Applies to conversations that run after you turn it on."},
    {"marketplace", "Marketplace",
     "Shows the Marketplace under Customize: one page to browse and install MCP servers, skills, plugins, Apps and automation templates, from the OpenHands extensions catalog and marketplaces you add."},
    {"intelligent_ui", "Intelligent interface",
     "A small helper model does little things for you: sums up what each project conversation is doing, suggests a reply, and tidies garbled answers from GLM models. It runs on a model you pick here, usually a fraction of a cent per use. You see what it spent, and a daily limit pauses these niceties when reached. Your agents keep working as before."},
    {"message_queue", "Queue messages",
     "While the agent works, send a message when it finishes its turn instead of after its current step (Alt+Enter, or the menu next to Send). Queued messages wait above the message box in this browser, where you can edit, send or remove them."}
  ]

  @doc """
  `feature_enabled_now`: whether the user has `key` on right now (the
  host's switches in a runtime). An unreadable settings file counts as off.
  """
  def enabled_now?(key), do: switch(key) == :on

  @doc """
  `require_feature_enabled`'s reading of `key`: `:on`, `:off`, or
  `:unreadable` when the settings file cannot be read (an OS error).
  """
  def switch(key) do
    case host_features() do
      %{} = host ->
        if Map.get(host, key, false) == true, do: :on, else: :off

      nil ->
        case Store.experimental_features(
               Store.new(Store.default_dir(), ActorBox.Conversations.Store.cipher())
             ) do
          %{} = switches -> if Map.get(switches, key) == true, do: :on, else: :off
          {:error, _} -> :unreadable
        end
    end
  end

  @doc """
  `require_feature_enabled(settings_store, key, off_detail)`: nil when on,
  else its 409.
  """
  def require(key, off_detail) do
    case switch(key) do
      :on ->
        nil

      :off ->
        {:json, 409, ActorBox.PyJSON.object(detail: off_detail)}

      :unreadable ->
        {:json, 409,
         ActorBox.PyJSON.object(detail: "Cannot read the settings file to check the feature flag")}
    end
  end

  @doc """
  `host_experimental_features`: the host's switches in a runtime
  (`OH_RUNTIME_EXPERIMENTAL_FEATURES`, a JSON object; known keys with
  boolean values), or nil when the variable is unset.
  """
  def host_features do
    case System.get_env("OH_RUNTIME_EXPERIMENTAL_FEATURES") do
      nil ->
        nil

      "" ->
        %{}

      raw ->
        case PyJSON.decode(raw) do
          {:ok, %Object{pairs: pairs}} ->
            for {key, value} <- pairs,
                is_boolean(value),
                List.keymember?(@features, key, 0),
                into: %{},
                do: {key, value}

          _ ->
            %{}
        end
    end
  end

  @doc "The features, in order: `{key, label, description}`."
  def features, do: @features

  @doc "`list_experimental_features`: every feature and whether it is on."
  def list do
    case Store.load(store()) do
      {:ok, settings} ->
        switches = if settings, do: Model.get(settings, "experimental_features"), else: %Object{}
        {:json, 200, Enum.map(@features, &flag(&1, switches))}

      {:error, reason} ->
        {:unhandled, "#{:file.format_error(reason)}: '#{Store.path(store())}'"}
    end
  end

  @doc "`update_experimental_feature`: turn `key` on or off."
  def update(key, body) do
    with {:ok, payload} <- validate(body) do
      case List.keyfind(@features, key, 0) do
        nil ->
          {:json, 404, %{detail: "Unknown experimental feature: #{key}"}}

        feature ->
          enabled = Map.fetch!(payload, "enabled")

          result =
            Store.update(store(), fn settings ->
              switches = Model.get(settings, "experimental_features")
              Model.put(settings, "experimental_features", Object.put(switches, key, enabled))
            end)

          case result do
            {:ok, settings} ->
              # Turning the inbox on follows the conversations live now.
              if key == "inbox" and enabled == true, do: ActorBox.Inbox.Outcome.watch_live()
              {:json, 200, flag(feature, Model.get(settings, "experimental_features"))}

            {:error, {:refused, _}} ->
              {:json, 409,
               %{detail: "Settings file is corrupted or encrypted with a different key"}}

            {:error, reason} ->
              {:unhandled, "#{:file.format_error(reason)}: '#{Store.path(store())}'"}
          end
      end
    end
  end

  defp validate(body) do
    case Body.validate("ExperimentalFeatureUpdate", body) do
      {:ok, payload} -> {:ok, payload}
      {:error, status, out} -> {:error, {:json, status, out}}
    end
  end

  defp flag({key, label, description}, switches) do
    PyJSON.object(
      key: key,
      label: label,
      description: description,
      enabled: Object.get(switches, key, false)
    )
  end

  defp store, do: Store.new(Store.default_dir(), Cipher.from_config(Config.current()))
end
