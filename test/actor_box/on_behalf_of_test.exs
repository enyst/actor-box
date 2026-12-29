defmodule ActorBox.OnBehalfOfTest do
  use ExUnit.Case, async: true

  alias ActorBox.{Access, Auth}
  alias ActorBox.Auth.Principal

  @agent %Principal{kind: :jwt, subject: "member:agent:bridge", name: "Bridge"}
  @header "x-openhands-on-behalf-of"

  defp person(value), do: Auth.with_on_behalf_of(@agent, [{@header, value}])

  # Expected values from Python's dict(urllib.parse.parse_qsl(value)).
  test "the header is read as parse_qsl reads it" do
    assert {:ok, %{on_behalf_of: {"slack:U1", "Dana Å%zz"}}} =
             person("id=slack%3AU1&name=Dana+%C3%85%zz")

    assert {:ok, %{on_behalf_of: {"slack:U1", "Y"}}} = person("id=slack:U1&name=x&name=Y")
    assert {:ok, %{on_behalf_of: {"slack:U1", "\uFFFD"}}} = person("id=slack%3AU1&name=%FF")
  end

  test "an id must name a platform, other than member or conversation" do
    for value <- [
          "id=SLACK:U1&name=a",
          "id=slack:&name=a",
          "id=member:github:1&name=a",
          "id=conversation:abc&name=a",
          "=a&id=x:y&name",
          "id=slack:U1&name=" <> String.duplicate("a", 201)
        ] do
      assert {:error, :unprocessable, _} = person(value), value
    end

    assert {:ok, _} = person("id=slack:U1&name=" <> String.duplicate("å", 200))
  end

  test "only an agent may send it; without it nothing changes" do
    member = %Principal{kind: :jwt, subject: "github:1"}

    assert {:error, :forbidden, "Only an agent may post on someone's behalf"} =
             Auth.with_on_behalf_of(member, [{@header, "id=slack:U1&name=a"}])

    assert {:ok, ^member} = Auth.with_on_behalf_of(member, [])
  end

  test "the write log line is ASCII, as json.dumps writes it" do
    path = Path.join(System.tmp_dir!(), "auth-log-#{System.unique_integer([:positive])}.jsonl")
    on_exit(fn -> File.rm(path) end)
    {:ok, principal} = person("id=slack:U1&name=%C3%85%F0%9F%98%80")
    :ok = Access.append(path, principal, "POST", "/api/x", %{})
    line = File.read!(path)
    assert line =~ ~S("on_behalf_of":{"id":"slack:U1","name":"\u00c5\ud83d\ude00"}})
    assert line =~ ~S("name":"Bridge")
  end
end
