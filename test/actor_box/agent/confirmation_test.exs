defmodule ActorBox.Agent.ConfirmationTest do
  use ExUnit.Case, async: true

  alias ActorBox.Agent.Confirmation
  alias ActorBox.PyJSON

  # security/confirmation_policy.py's should_confirm.
  test "each policy's verdict per risk" do
    always = PyJSON.object(kind: "AlwaysConfirm")
    never = PyJSON.object(kind: "NeverConfirm")
    risky = PyJSON.object(threshold: "HIGH", confirm_unknown: true, kind: "ConfirmRisky")
    medium = PyJSON.object(threshold: "MEDIUM", confirm_unknown: false, kind: "ConfirmRisky")

    for risk <- ~w(UNKNOWN LOW MEDIUM HIGH) do
      assert Confirmation.should_confirm?(always, risk)
      refute Confirmation.should_confirm?(never, risk)
    end

    assert Enum.map(~w(UNKNOWN LOW MEDIUM HIGH), &Confirmation.should_confirm?(risky, &1)) ==
             [true, false, false, true]

    assert Enum.map(~w(UNKNOWN LOW MEDIUM HIGH), &Confirmation.should_confirm?(medium, &1)) ==
             [false, false, true, true]

    refute Confirmation.confirm?(always, [])
    assert Confirmation.confirm?(risky, ["LOW", "HIGH"])
  end
end
