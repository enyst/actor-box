defmodule ActorBox.ConfigTest do
  use ExUnit.Case, async: true
  alias ActorBox.Config
  alias ActorBox.Config.Env

  @tmp System.tmp_dir!()

  defp load(env, file \\ nil) do
    path = Path.join(@tmp, "actor-box-config-#{Base.encode16(:crypto.strong_rand_bytes(8))}.json")
    if file, do: File.write!(path, JSON.encode!(file))
    Config.load(env, path)
  end

  # Config.max_concurrent_runs: int = Field(default=10, ge=1), lax as
  # pydantic is (checked against the Python model).
  test "max_concurrent_runs is validated when loaded; only an omitted one is 10" do
    assert ActorBox.Conversations.RunSlots.limit(load(%{})) == 10

    for {given, want} <- [{"1", 1}, {" 2 ", 2}, {3.0, 3}, {true, 1}, {4, 4}] do
      config = load(%{}, %{"max_concurrent_runs" => given})
      assert config.extra["max_concurrent_runs"] == want
      assert ActorBox.Conversations.RunSlots.limit(config) == want
    end

    for bad <- [0, nil, "x", -1] do
      assert_raise ArgumentError, ~r/max_concurrent_runs/, fn ->
        load(%{}, %{"max_concurrent_runs" => bad})
      end
    end

    assert load(%{"OH_MAX_CONCURRENT_RUNS" => "2"}).extra["max_concurrent_runs"] == 2
  end

  test "defaults match the Python server's" do
    config = load(%{})
    assert config.session_api_keys == []
    assert config.auth_token_max_lifetime_seconds == 3600
    assert config.auth_token_leeway_seconds == 30
    refute config.auth_disabled
    assert config.secret_key == nil
  end

  test "lists read sequentially from _0, _1, ... and drop empty keys" do
    config =
      load(%{
        "OH_SESSION_API_KEYS_0" => "a",
        "OH_SESSION_API_KEYS_1" => "",
        "OH_SESSION_API_KEYS_3" => "skipped"
      })

    assert config.session_api_keys == ["a"]
  end

  test "a list may be JSON, with per-index variables on top" do
    env = %{
      "OH_ALLOW_CORS_ORIGINS" => ~s(["https://a.test", "https://b.test"]),
      "OH_ALLOW_CORS_ORIGINS_1" => "https://c.test"
    }

    assert load(env).allow_cors_origins == ["https://a.test", "https://c.test"]
  end

  test "the legacy SESSION_API_KEY applies only without session_api_keys" do
    assert load(%{"SESSION_API_KEY" => "legacy"}).session_api_keys == ["legacy"]

    assert load(%{"SESSION_API_KEY" => "legacy", "OH_SESSION_API_KEYS_0" => "new"}).session_api_keys ==
             ["new"]
  end

  test "a blank secret key falls back to the session key" do
    assert load(%{"OH_SESSION_API_KEYS_0" => "k"}).secret_key == "k"
    assert load(%{"OH_SECRET_KEY" => "  ", "SESSION_API_KEY" => "legacy"}).secret_key == "legacy"
    assert load(%{"OH_SECRET_KEY" => "s", "SESSION_API_KEY" => "legacy"}).secret_key == "s"
  end

  test "environment values override the file; _IS_NONE clears a file value" do
    file = %{
      "allow_cors_origin_regex" => "https://.*\\.test",
      "auth_token_leeway_seconds" => 5,
      "web_url" => "https://x.test",
      "future_field" => 1
    }

    config = load(%{"OH_AUTH_TOKEN_LEEWAY_SECONDS" => "7", "OH_WEB_URL_IS_NONE" => "1"}, file)
    assert config.auth_token_leeway_seconds == 7
    assert config.allow_cors_origin_regex == "https://.*\\.test"
    assert config.web_url == nil
    assert config.extra == %{"future_field" => 1}
  end

  test "the paths actor-box uses read from the environment over the file, into extra" do
    file = %{"conversations_path" => "file/conv", "bash_events_dir" => "file/bash"}

    config =
      load(
        %{"OH_CONVERSATIONS_PATH" => "env/conv", "OH_CONVERSATION_WORKTREE_ROOT" => "env/wt"},
        file
      )

    assert config.extra == %{
             "conversations_path" => "env/conv",
             "bash_events_dir" => "file/bash",
             "conversation_worktree_root" => "env/wt"
           }
  end

  test "path fields are normalized as pydantic's Path: an empty override is \".\"" do
    file = %{"conversations_path" => "file/conv", "bash_events_dir" => "a//b/./"}
    config = load(%{"OH_CONVERSATIONS_PATH" => ""}, file)
    assert config.extra == %{"conversations_path" => ".", "bash_events_dir" => "a/b"}
  end

  test "static_files_path reads from the environment, and _IS_NONE clears the file's" do
    file = %{"static_files_path" => "file/static/"}
    assert load(%{}, file).extra == %{"static_files_path" => "file/static"}

    assert load(%{"OH_STATIC_FILES_PATH" => "env/s"}, file).extra == %{
             "static_files_path" => "env/s"
           }

    assert load(%{"OH_STATIC_FILES_PATH_IS_NONE" => "1"}, file).extra == %{
             "static_files_path" => nil
           }
  end

  test "booleans are true only for 1 or true" do
    assert load(%{"OH_AUTH_DISABLED" => "TRUE"}).auth_disabled
    assert load(%{"OH_AUTH_DISABLED" => "1"}).auth_disabled
    refute load(%{"OH_AUTH_DISABLED" => "yes"}).auth_disabled
  end

  test "issuer keys read from the environment, field by field" do
    key = ActorBox.Test.TokenSigner.new_key()

    env = %{
      "OH_AUTH_PUBLIC_KEYS_0_KID" => "k1",
      "OH_AUTH_PUBLIC_KEYS_0_PUBLIC_KEY" => key.pem,
      "OH_AUTH_PUBLIC_KEYS_0_ISSUER" => "https://canvas.test",
      "OH_AUTH_PUBLIC_KEYS_0_AUDIENCE" => "agent-server"
    }

    assert [%{kid: "k1", scopes: ["api", "api:read"]}] = load(env).auth_public_keys
  end

  test "file values are coerced as pydantic does, so Python's accepted files start" do
    file = %{
      "auth_token_leeway_seconds" => "15",
      "auth_token_max_lifetime_seconds" => 600.0,
      "auth_disabled" => "yes",
      "deferred_init" => 0
    }

    config = load(%{}, file)
    assert config.auth_token_leeway_seconds == 15
    assert config.auth_token_max_lifetime_seconds == 600
    assert config.auth_disabled
    refute config.deferred_init
    assert_raise ArgumentError, fn -> load(%{}, %{"auth_token_leeway_seconds" => "1.5"}) end
    assert_raise ArgumentError, fn -> load(%{}, %{"auth_disabled" => "maybe"}) end
  end

  test "integers follow pydantic's lax rules (checked against pydantic 2)" do
    leeway = fn v -> load(%{}, %{"auth_token_leeway_seconds" => v}).auth_token_leeway_seconds end

    for {input, expected} <- [
          {"15.0", 15},
          {"15.00", 15},
          {"1_000", 1000},
          {" +1_0.0 ", 10},
          {"\t7\n", 7},
          {"0015", 15},
          {"-0", 0},
          {"-0.0", 0},
          {false, 0},
          {true, 1},
          {15.0, 15}
        ] do
      assert leeway.(input) == expected, "#{inspect(input)} should load as #{expected}"
    end

    for input <- [
          "1.5",
          "15.",
          ".0",
          "1e2",
          "1.0e0",
          "0x10",
          "1__0",
          "_1",
          "1_",
          "1 0",
          "- 1",
          "+-1",
          "1_0.0_0",
          "٣",
          "",
          1.5,
          1.0e20,
          nil
        ] do
      assert_raise ArgumentError, fn -> leeway.(input) end
    end
  end

  test "integers from the environment follow Python's int()" do
    for field <- ["AUTH_TOKEN_LEEWAY_SECONDS", "AUTH_TOKEN_MAX_LIFETIME_SECONDS"] do
      read = fn v ->
        config = load(%{("OH_" <> field) => v})
        Map.fetch!(config, field |> String.downcase() |> String.to_atom())
      end

      for {input, expected} <- [
            {"1_000", 1000},
            {" 15 ", 15},
            {"\t7\n", 7},
            {"+3", 3},
            {"0015", 15}
          ] do
        assert read.(input) == expected, "OH_#{field}=#{inspect(input)} should be #{expected}"
      end

      # int() takes no fraction, unlike pydantic reading the file.
      for input <- ["15.0", "1.5", "1e2", "0x10", "1__0", "_1", "1 0", ""] do
        assert_raise ArgumentError, fn -> read.(input) end
      end
    end
  end

  test "booleans follow pydantic's lax rules: any case, no trimming, 0 and 1" do
    disabled = fn v -> load(%{}, %{"auth_disabled" => v}).auth_disabled end

    for input <- ["TRUE", "tRuE", "Y", "On", 1, 1.0], do: assert(disabled.(input))
    for input <- ["off", "F", "No", 0, 0.0], do: refute(disabled.(input))

    for input <- [" true ", "\ttrue", "true\n", "1.0", "2", "", 2, 1.5, nil] do
      assert_raise ArgumentError, fn -> disabled.(input) end
    end
  end

  test "the root path comes from web_url's path" do
    assert ActorBox.Config.root_path(load(%{})) == ""
    assert ActorBox.Config.root_path(load(%{"OH_WEB_URL" => "https://x.test/agent/"})) == "/agent"
    assert ActorBox.Config.root_path(load(%{"OH_WEB_URL" => "https://x.test"})) == ""
  end

  test "an invalid value stops the server from starting" do
    assert_raise ArgumentError, fn -> load(%{}, %{"auth_token_max_lifetime_seconds" => 0}) end

    assert_raise ArgumentError, fn ->
      load(%{}, %{
        "auth_public_keys" => [
          %{"kid" => "k", "public_key" => "nope", "issuer" => "i", "audience" => "a"}
        ]
      })
    end

    assert_raise ArgumentError, fn -> load(%{"OH_AUTH_TOKEN_LEEWAY_SECONDS" => "soon"}) end

    key = ActorBox.Test.TokenSigner.new_key()
    entry = ActorBox.Test.TokenSigner.config_entry(key)

    assert_raise ArgumentError, ~r/unique kid/, fn ->
      load(%{}, %{"auth_public_keys" => [entry, entry]})
    end

    assert_raise ArgumentError, ~r/whitespace/, fn ->
      load(%{}, %{"auth_public_keys" => [Map.put(entry, "scopes", ["api read"])]})
    end
  end

  test "merge follows Python: dicts by key, lists by index, nil keeps unless it overrides" do
    assert Env.merge(%{"a" => 1, "b" => [1, 2]}, %{"b" => [9], "c" => 3}) == %{
             "a" => 1,
             "b" => [9, 2],
             "c" => 3
           }

    assert Env.merge(1, nil) == 1
    assert Env.merge(1, nil, none_overrides: true) == nil
    assert Env.merge(:missing, 2) == 2
  end
end
