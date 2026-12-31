defmodule ActorBox.Settings.PyReprTest do
  use ExUnit.Case, async: true

  alias ActorBox.Settings.Validators

  # repr(...) on Python 3.13 (Unicode 15.1), recorded by hand.
  test "repr escapes what str.isprintable() rejects, as Python writes it" do
    assert Validators.py_repr("a\u202fb\u00adc\u{e0001}d\u0378e\u200bf") ==
             ~S('a\u202fb\xadc\U000e0001d\u0378e\u200bf')

    assert Validators.py_repr("tab\there\u00a0é😀 x") == ~S('tab\there\xa0é😀 x')
    assert Validators.py_repr("it's") == ~S("it's")
  end
end
