defmodule ActorBox.InternalCredentialTest do
  use ExUnit.Case, async: true

  alias ActorBox.{Auth, Config, InternalCredential}

  test "the process's own credential passes wherever a session key does" do
    keyed = %Config{session_api_keys: ["the-key"]}
    open = %Config{}
    own = InternalCredential.value()

    assert byte_size(own) >= 43

    assert {:ok, %Auth.Principal{kind: :internal, role: :write, subject: nil}} =
             Auth.authenticate(keyed, [nil, own])

    # Even with no key configured, a caller presenting it is the server itself.
    assert {:ok, %Auth.Principal{kind: :internal}} = Auth.authenticate(open, [own])

    assert {:ok, %Auth.Principal{kind: :session_api_key}} =
             Auth.authenticate(keyed, ["the-key"])

    assert :error = Auth.authenticate(keyed, [own <> "x"])
    assert :error = Auth.authenticate(keyed, [""])
    refute InternalCredential.internal?(nil)
  end
end
