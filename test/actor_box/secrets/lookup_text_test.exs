defmodule ActorBox.Secrets.LookupTextTest do
  # A LookupSecret's answer decoded as httpx's response.text decodes it,
  # for the Content-Type spellings recorded by
  # scripts/fixtures/gen_lookup_text.py.
  use ExUnit.Case, async: true

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Secrets.Registry

  @fixture_path "test/fixtures/lookup_text.json"
  @external_resource @fixture_path
  {:ok, fixture} = PyJSON.decode(File.read!(@fixture_path))

  for case_ <- Object.get(fixture, "cases") do
    @case case_
    test "decoded as httpx does: #{Object.get(case_, "content_type")}" do
      body = Base.decode64!(Object.get(@case, "body"))

      assert Registry.text(body, Object.get(@case, "content_type")) ==
               Object.get(@case, "text")
    end
  end
end
