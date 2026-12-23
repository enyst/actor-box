defmodule ActorBox.SettingsTest do
  # test/fixtures/settings_pydantic.json is recorded from the Python server's
  # PersistedSettings and FileSettingsStore (scripts/fixtures/gen_settings.py).
  use ExUnit.Case, async: true

  @moduletag :capture_log

  alias ActorBox.{Cipher, PyJSON}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.{Model, Store}

  @fixture_path "test/fixtures/settings_pydantic.json"
  @external_resource @fixture_path
  {:ok, fixture} = PyJSON.decode(File.read!(@fixture_path))
  @fixture fixture

  defp f(key), do: Object.get(@fixture, key)

  defp cipher(nil), do: nil
  defp cipher("current"), do: Cipher.new(f("key"))
  defp cipher("both"), do: Cipher.new(f("key"), [f("previous")])
  defp cipher("old"), do: Cipher.new(f("previous"))
  defp cipher("wrong"), do: Cipher.new(f("wrong"))

  # current_datetime values the clock made at load time read "<now>", as in
  # the fixture.
  defp scrub(%Object{pairs: pairs}) do
    %Object{
      pairs:
        Enum.map(pairs, fn
          {"current_datetime", value} when is_binary(value) ->
            {"current_datetime", scrub_now(value)}

          {k, v} ->
            {k, scrub(v)}
        end)
    }
  end

  defp scrub(list) when is_list(list), do: Enum.map(list, &scrub/1)
  defp scrub(value), do: value

  defp scrub_now(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _} ->
        if abs(DateTime.diff(dt, DateTime.utc_now())) < 86_400, do: "<now>", else: value

      _ ->
        value
    end
  end

  # Every Fernet token replaced by its plaintext, so encrypted dumps made
  # with fresh IVs compare.
  defp decrypt_all(%Object{pairs: pairs}, c),
    do: %Object{pairs: Enum.map(pairs, fn {k, v} -> {k, decrypt_all(v, c)} end)}

  defp decrypt_all(list, c) when is_list(list), do: Enum.map(list, &decrypt_all(&1, c))

  defp decrypt_all("gAAAAA" <> _ = token, c) do
    {:ok, plain} = Cipher.decrypt(c, token)
    {:token, plain}
  end

  defp decrypt_all(value, _c), do: value

  defp context(case_) do
    case cipher(Object.get(case_, "cipher")) do
      nil -> %{}
      c -> %{cipher: c, strict: Object.get(case_, "strict")}
    end
  end

  for case_ <- Object.get(fixture, "cases") do
    name = Object.get(case_, "name")
    @case case_

    test "settings.json case: #{name}" do
      case_ = @case
      result = Model.from_persisted(Object.get(case_, "file"), context(case_))

      cond do
        dumps = Object.get(case_, "dumps") ->
          assert {:ok, %Model{} = settings} = result
          plaintext = Object.get(dumps, "plaintext")
          assert scrub(Model.dump(settings, :plaintext)) == plaintext

          redact = Object.get(dumps, "redact", plaintext)
          assert scrub(Model.dump(settings, :redact)) == redact

          both = cipher("both")
          expected = decrypt_all(Object.get(dumps, "encrypted", plaintext), both)

          ours =
            settings
            |> Model.dump({:encrypted, cipher("current")})
            |> scrub()
            |> decrypt_all(both)

          assert ours == expected

        errors = Object.get(case_, "errors") ->
          assert {:error, {:validation, ours}} = result
          assert Enum.map(ours, &Model.render_error/1) == errors

        exception = Object.get(case_, "exception") ->
          message = Object.get(exception, "message")

          case Object.get(exception, "type") do
            "SecretDecryptionError" -> assert result == {:error, {:decryption, message}}
            type -> assert result == {:error, {:exception, type, message}}
          end
      end
    end
  end

  test "a file saved in plaintext is byte for byte the Python server's" do
    {:ok, settings} = Model.from_persisted(f("plain_settings"))
    assert Store.encode(settings, nil) == f("plaintext_save")

    # And from the file Python encrypted, decrypted with the same key.
    {:ok, encrypted} = PyJSON.decode(f("encrypted_save"))
    {:ok, settings} = Model.from_persisted(encrypted, %{cipher: cipher("current")})
    assert Store.encode(settings, nil) == f("plaintext_save")
  end

  test "an encrypted save holds the same values under the key" do
    {:ok, settings} = Model.from_persisted(f("plain_settings"))
    {:ok, ours} = PyJSON.decode(Store.encode(settings, cipher("current")))
    {:ok, theirs} = PyJSON.decode(f("encrypted_save"))
    assert decrypt_all(ours, cipher("current")) == decrypt_all(theirs, cipher("current"))
  end

  test "a token kept as given is kept under the current key and rotated from a previous one" do
    rotation = f("rotation")
    {:ok, settings} = Model.from_persisted(Object.get(rotation, "file"))
    ours = settings |> Model.dump({:encrypted, cipher("both")}) |> scrub()
    theirs = Object.get(rotation, "dump_both")

    llm = fn dump -> dump |> Object.get("agent_settings") |> Object.get("llm") end

    critic = fn dump ->
      dump
      |> Object.get("agent_settings")
      |> Object.get("verification")
      |> Object.get("critic_api_key")
    end

    assert Object.get(llm.(ours), "api_key") == Object.get(llm.(theirs), "api_key")
    assert Cipher.current?(cipher("both"), critic.(ours))
    assert Cipher.decrypt(cipher("current"), critic.(ours)) == {:ok, "old-token"}
    assert decrypt_all(ours, cipher("both")) == decrypt_all(theirs, cipher("both"))
  end

  test "an encrypted dump without a cipher raises MissingCipherError, as Python does" do
    assert Object.get(f("missing_cipher"), "is_missing_cipher")
    {:ok, settings} = Model.from_persisted(f("plain_settings"))
    assert_raise Model.MissingCipherError, fn -> Model.dump(settings, {:encrypted, nil}) end
    # With no secret set there is nothing to encrypt.
    assert Model.dump(elem(Model.default(), 1), {:encrypted, nil})
  end

  test "string lengths count code points, as pydantic does" do
    # "e" + U+0301 is one grapheme and two code points. persona's limit is
    # 65,536 (pydantic 2: 32,768 pairs load, 32,769 give string_too_long),
    # so a grapheme count would save a file the Python server refuses.
    persona = fn pairs ->
      {:ok, doc} =
        PyJSON.decode(
          JSON.encode!(%{"agent_settings" => %{"persona" => String.duplicate("e\u0301", pairs)}})
        )

      Model.from_persisted(doc)
    end

    assert {:ok, _} = persona.(32_768)
    assert {:error, {:validation, [error]}} = persona.(32_769)
    assert error.type == "string_too_long"
    assert error.loc == ["openhands", "persona"]
    assert Object.get(error.ctx, "max_length") == 65_536
  end

  test "defaults fill every field, current_datetime from the clock" do
    {:ok, settings} = Model.default()
    dump = Model.dump(settings, :plaintext)
    context = dump |> Object.get("agent_settings") |> Object.get("agent_context")

    assert Object.get(context, "current_datetime") =~
             ~r/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d{6})?(Z|[+-]\d\d:\d\d)\z/

    assert scrub_now(Model.now_iso()) == "<now>"
  end

  test "the engine knows every keyword of the generated schema" do
    known = MapSet.new(Model.known_keywords())

    walk = fn
      walk, %Object{pairs: pairs} ->
        Enum.flat_map(pairs, fn
          {"properties", %Object{pairs: props}} ->
            Enum.flat_map(props, fn {_, s} -> walk.(walk, s) end)

          {k, _} when k in ["default", "const", "enum"] ->
            [k]

          {"discriminator", _} ->
            ["discriminator"]

          {k, v} ->
            [k | walk.(walk, v)]
        end)

      walk, list when is_list(list) ->
        Enum.flat_map(list, &walk.(walk, &1))

      _, _ ->
        []
    end

    used =
      Model.all_definitions() |> Map.values() |> Enum.flat_map(&walk.(walk, &1)) |> MapSet.new()

    assert MapSet.subset?(used, known), inspect(MapSet.difference(used, known))
  end

  describe "the store" do
    @describetag :tmp_dir

    for case_ <- Object.get(fixture, "store") do
      @case case_
      test "verdicts: #{Object.get(case_, "name")}", %{tmp_dir: dir} do
        case_ = @case

        bytes =
          case Object.get(case_, "bytes") do
            nil ->
              case_ |> Object.get("bytes_latin1") |> :unicode.characters_to_binary(:utf8, :latin1)

            text ->
              text
          end

        File.write!(Path.join(dir, "settings.json"), bytes)
        store = Store.new(dir, cipher(Object.get(case_, "cipher")))
        verdicts = Object.get(case_, "verdicts")

        for strict <- [false, true] do
          expected_load = Object.get(verdicts, "load_strict_#{strict}")
          expected_existing = Object.get(verdicts, "load_existing_strict_#{strict}")

          assert verdict(Store.load(store, strict: strict)) == expected_load
          assert verdict(Store.load_existing(store, strict: strict)) == expected_existing
        end
      end
    end

    defp verdict({:ok, nil}), do: "none"
    defp verdict({:ok, %Model{}}), do: "settings"
    defp verdict({:error, {:unreadable, reason}}), do: Atom.to_string(reason)

    test "save writes owner-only, atomically, as Python names its files", %{tmp_dir: dir} do
      target = Path.join([dir, "a", "b"])
      store = Store.new(target, cipher("current"))
      {:ok, settings} = Model.from_persisted(f("plain_settings"))
      assert :ok = Store.save(store, settings)

      assert mode(Path.join(target, "settings.json")) ==
               String.to_integer(String.trim_leading(f("file_mode"), "0o"), 8)

      assert mode(target) == String.to_integer(String.trim_leading(f("dir_mode"), "0o"), 8)
      assert mode(Path.join(dir, "a")) == 0o700
      assert File.ls!(target) == ["settings.json"]

      assert {:ok, loaded} = Store.load_existing(store, strict: true)
      assert Model.dump(loaded, :plaintext) == Model.dump(settings, :plaintext)
      refute File.read!(Path.join(target, "settings.json")) =~ "sk-ant"
    end

    test "update starts from the defaults, holds the lock file and refuses an unreadable file", %{
      tmp_dir: dir
    } do
      store = Store.new(dir, cipher("current"))

      assert {:ok, updated} =
               Store.update(store, fn settings -> Model.put(settings, "active_profile", "p") end)

      assert Model.get(updated, "active_profile") == "p"
      assert mode(Path.join(dir, ".settings.lock")) == 0o600
      assert {:ok, loaded} = Store.load(store)
      assert Model.get(loaded, "active_profile") == "p"

      # A file under another key: refused, and left as it was.
      {:ok, settings} = Model.from_persisted(f("plain_settings"))
      :ok = Store.save(Store.new(dir, cipher("wrong")), settings)
      before = File.read!(Path.join(dir, "settings.json"))
      assert {:error, {:refused, message}} = Store.update(store, & &1)
      assert message =~ "Refusing to overwrite with defaults"
      assert File.read!(Path.join(dir, "settings.json")) == before
    end

    test "concurrent updates in one node do not lose writes", %{tmp_dir: dir} do
      store = Store.new(dir, nil)

      1..20
      |> Enum.map(fn i ->
        Task.async(fn ->
          Store.update(store, fn s ->
            features = Model.get(s, "experimental_features")
            Model.put(s, "experimental_features", Object.put(features, "f#{i}", true))
          end)
        end)
      end)
      |> Enum.each(&Task.await/1)

      assert map_size(Store.experimental_features(store)) == 20
    end

    test "reencrypt rewrites values saved under a previous key", %{tmp_dir: dir} do
      {:ok, settings} = Model.from_persisted(f("plain_settings"))
      :ok = Store.save(Store.new(dir, cipher("old")), settings)
      store = Store.new(dir, cipher("both"))

      assert Store.reencrypt(store) == {:ok, true}
      assert Store.reencrypt(store) == {:ok, false}
      assert {:ok, loaded} = Store.load_existing(Store.new(dir, cipher("current")), strict: true)
      assert Model.dump(loaded, :plaintext) == Model.dump(settings, :plaintext)
    end

    test "refuses the filenames Python refuses" do
      for bad <- ["", "a/b", ".hidden", "x.", "CON.json", "nul"] do
        assert_raise ArgumentError, fn -> Store.new("/tmp", nil, bad) end
      end
    end
  end

  # Python's FileSettingsStore reads a file actor-box wrote. Runs when
  # ACTOR_BOX_PYTHON names the agent server's interpreter:
  #   ACTOR_BOX_PYTHON=$AGENT_SERVER/.venv/bin/python mix test --include python
  @tag :python
  @tag :tmp_dir
  test "the Python server loads settings.json as actor-box wrote it", %{tmp_dir: dir} do
    python = System.fetch_env!("ACTOR_BOX_PYTHON")
    {:ok, settings} = Model.from_persisted(f("plain_settings"))
    :ok = Store.save(Store.new(dir, cipher("current")), settings)

    script = Path.expand("scripts/fixtures/check_settings_store.py")

    {out, 0} =
      System.cmd(python, ["-I", script, dir, f("key")],
        cd: System.tmp_dir!(),
        env: [{"OPENHANDS_SUPPRESS_BANNER", "1"}],
        stderr_to_stdout: false
      )

    {:ok, result} = PyJSON.decode(out)
    assert Object.get(result, "mode") == "0o600"
    assert Object.get(result, "load_existing") == Model.dump(settings, :plaintext)
    # Python's own save of what it loaded is byte for byte actor-box's.
    assert Object.get(result, "plaintext_save") == Store.encode(settings, nil)
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)
end
