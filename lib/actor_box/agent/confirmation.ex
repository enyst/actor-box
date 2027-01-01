defmodule ActorBox.Agent.Confirmation do
  @moduledoc """
  Confirmation mode, as the SDK's agent applies it to a step's actions
  (`Agent._analyze_for_confirmation`, `_set_confirmation_status`) and its
  policies (`security/confirmation_policy.py`) decide.

    * A single `finish` or `think`, or a single call to a read-only tool
      that ends the turn, never waits; nor does a step without actions.
    * Without a security analyzer every action's risk is UNKNOWN and no
      verdict is recorded.
    * With `LLMSecurityAnalyzer` each action's risk is the one the model
      gave (`security_risk`, see `ActorBox.Agent.ToolCalls`), recorded as a
      `SecurityAnalysisEvent` whatever the policy. Other analyzers are not
      ported.
    * `AlwaysConfirm` waits on any risk, `NeverConfirm` on none,
      `ConfirmRisky` on UNKNOWN when `confirm_unknown`, else on a risk at
      or above its `threshold` (LOW < MEDIUM < HIGH).
  """

  alias ActorBox.Conversations.EventLog
  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.Model

  @analyzers ~w(LLMSecurityAnalyzer)

  @doc """
  The risks of `actions` (logged `ActionEvent`s) under `state`'s analyzer:
  `{risks, event}` with the `SecurityAnalysisEvent` or nil, or
  `{:not_ported, kind}` for an analyzer actor-box does not have.
  """
  def analyze(state, actions, tools) do
    analyzer = state |> Model.get("security_analyzer") |> Model.dump(:plaintext)

    cond do
      actions == [] or exempt?(actions, tools) ->
        {[], nil}

      analyzer == nil ->
        {Enum.map(actions, fn _ -> "UNKNOWN" end), nil}

      Object.get(analyzer, "kind") not in @analyzers ->
        {:not_ported, Object.get(analyzer, "kind")}

      true ->
        risks = Enum.map(actions, &Object.get(&1, "security_risk", "UNKNOWN"))
        policy = state |> Model.get("confirmation_policy") |> Model.dump(:plaintext) |> kind()

        event =
          PyJSON.object(
            id: EventLog.uuid4(),
            timestamp: EventLog.timestamp(),
            source: "environment",
            analyzer: Object.get(analyzer, "kind"),
            policy: policy,
            risks: %Object{
              pairs: Enum.zip(Enum.map(actions, &Object.get(&1, "id")), risks)
            },
            details: %Object{},
            kind: "SecurityAnalysisEvent"
          )

        {risks, event}
    end
  end

  @doc "Whether `policy` (a dumped confirmation policy) waits on any of `risks`."
  def confirm?(policy, risks), do: Enum.any?(risks, &should_confirm?(policy, &1))

  @doc "`ConfirmationPolicyBase.should_confirm`."
  def should_confirm?(policy, risk) do
    case kind(policy) do
      "AlwaysConfirm" ->
        true

      "NeverConfirm" ->
        false

      "ConfirmRisky" ->
        if risk == "UNKNOWN",
          do: Object.get(policy, "confirm_unknown", true) != false,
          else: level(risk) >= level(Object.get(policy, "threshold", "HIGH"))

      _ ->
        false
    end
  end

  defp level("LOW"), do: 1
  defp level("MEDIUM"), do: 2
  defp level("HIGH"), do: 3
  defp level(_), do: 0

  defp kind(%Object{} = policy), do: Object.get(policy, "kind")
  defp kind(_), do: nil

  # A lone finish or think, or a lone read-only call that ends the turn.
  defp exempt?([action], tools) do
    kind = action |> Object.get("action") |> Object.get("kind")
    tool = Enum.find(tools, &(&1.name == Object.get(action, "tool_name")))

    kind in ["FinishAction", "ThinkAction"] or
      (tool != nil and Object.get(tool.event, "kind") == "AskUserTool" and
         match?(%Object{}, Object.get(tool.event, "annotations")) and
         Object.get(Object.get(tool.event, "annotations"), "readOnlyHint") == true)
  end

  defp exempt?(_actions, _tools), do: false
end
