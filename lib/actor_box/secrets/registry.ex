defmodule ActorBox.Secrets.Registry do
  @moduledoc """
  The SDK's `SecretRegistry` at run time, for a conversation's
  `secret_registry.secret_sources` (a plaintext dump): each source's
  value, as `SecretSource.get_value` gives it, and the values resolved so
  far, which every output is masked with.

  - A `StaticSecret` is its value.
  - A `LookupSecret` is answered by this server itself when its URL is
    one of this server's own `/api/settings/secrets/NAME` routes
    (`local_secret_resolver`, against `OH_INTERNAL_SERVER_URL`, by default
    `http://127.0.0.1:8000`): the stored value, or a lease minted by the
    credential gate for a stored gate reference. Any other URL is fetched
    (`GET` with the source's headers, 30 s, a non-2xx answer an error),
    and so is one of this server's own URLs whose name it does not store.
    A source with `scope: "gate:v1"` must resolve to a gate lease.

  Resolved values are kept per conversation in memory, as the registry's
  private `_exported_values` are: `resolve_uncached/2` resolves the
  sources not resolved yet (a failed one is not tried again for 60 s), and
  `values/1` lists what is known, for masking. A `GateError` refuses the
  command that needs the secret (`env_for/3`); ordinary failures leave the
  secret out.
  """

  use Agent

  alias ActorBox.{Cipher, Config}
  alias ActorBox.PyJSON.Object
  alias ActorBox.Secrets.Egress
  alias ActorBox.Secrets.Store, as: SecretsStore
  alias ActorBox.Settings.Store

  @retry_after_ms 60_000
  @prefix "/api/settings/secrets/"
  @loopback ["127.0.0.1", "localhost", "::1"]

  def start_link(_), do: Agent.start_link(fn -> %{} end, name: __MODULE__)

  @doc "The sources of a conversation's state: `[{name, source}]`."
  def sources(state) do
    alias ActorBox.Settings.Model

    with %Model{} = registry <- Model.get(state, "secret_registry"),
         %Object{pairs: pairs} <-
           registry |> Model.dump(:plaintext) |> Object.get("secret_sources") do
      for {name, %Object{} = source} <- pairs, do: {name, source}
    else
      _ -> []
    end
  end

  @doc "The values resolved so far for conversation `key`: `[{name, value}]`."
  def values(key) do
    Agent.get(__MODULE__, fn all -> all |> Map.get(key, %{exported: []}) |> Map.get(:exported) end)
  end

  @doc "Forget conversation `key`'s resolved values."
  def forget(key), do: Agent.update(__MODULE__, &Map.delete(&1, key))

  @doc """
  `resolve_uncached_values`: each source not resolved yet (and not failed
  in the last 60 s), in order; a failure, a `GateError` included, is
  remembered. Returns `values/1`.
  """
  def resolve_uncached(key, sources) do
    now = System.monotonic_time(:millisecond)
    %{failed: failed} = state(key)

    Enum.each(sources, fn {name, source} ->
      cached = List.keymember?(values(key), name, 0)
      failed_at = Map.get(failed, name)
      recent = failed_at != nil and now - failed_at < @retry_after_ms

      unless cached or recent do
        case get_value(source) do
          {:ok, value} when is_binary(value) and value != "" -> track(key, name, value)
          _ -> fail(key, name, now)
        end
      end
    end)

    values(key)
  end

  @doc """
  `get_secrets_as_env_vars`: the sources whose names `command` mentions
  (any case), each resolved afresh; `{:ok, [{name, value}]}` with the
  non-empty values (tracked for masking), or the first `GateError`.
  """
  def env_for(key, sources, command) do
    lower = String.downcase(command)

    sources
    |> Enum.filter(fn {name, _} -> String.contains?(lower, String.downcase(name)) end)
    |> Enum.reduce_while({:ok, []}, fn {name, source}, {:ok, acc} ->
      case get_value(source) do
        {:ok, value} when is_binary(value) and value != "" ->
          track(key, name, value)
          {:cont, {:ok, acc ++ [{name, value}]}}

        {:error, {:gate, _}} = error ->
          {:halt, error}

        _ ->
          {:cont, {:ok, acc}}
      end
    end)
  end

  @doc """
  `SecretSource.get_value`: `{:ok, value}` (nil when there is none),
  `{:error, {:gate, message}}`, or `{:error, reason}`.
  """
  def get_value(%Object{} = source) do
    case Object.get(source, "kind") do
      "LookupSecret" -> lookup(source)
      _ -> {:ok, Object.get(source, "value")}
    end
  end

  defp lookup(source) do
    url = Object.get(source, "url")

    with {:ok, local} <- resolve_locally(url) do
      cond do
        Object.get(source, "scope") == Egress.scope() and not Egress.lease?(local) ->
          Egress.error("Protected secret requires a local gate lease.")

        local != nil ->
          {:ok, local}

        true ->
          fetch(url, Object.get(source, "headers"))
      end
    end
  end

  # local_secret_resolver: this server's own secret URL answered from its
  # store, without a request. nil when the URL is not this server's, or the
  # name is not stored (then the request is made, as in Python).
  defp resolve_locally(url) do
    case own_secret_name(url) do
      nil ->
        {:ok, nil}

      name ->
        store = SecretsStore.new(Store.default_dir(), Cipher.from_config(Config.current()))

        case SecretsStore.get_for_local_resolution(store, name) do
          {:ok, nil} ->
            if Egress.supports_slot?(name) and Egress.opted_in?(),
              do: Egress.error("Missing credential gate registration."),
              else: {:ok, nil}

          {:ok, value} ->
            if Egress.protected?(value), do: Egress.mint(value, name), else: {:ok, value}

          {:error, {:gate, _}} = error ->
            error

          {:error, _} ->
            # A resolver that raises otherwise falls through to the request.
            {:ok, nil}
        end
    end
  end

  defp own_secret_name(url) when is_binary(url) do
    parsed = URI.parse(url)
    server = URI.parse(System.get_env("OH_INTERNAL_SERVER_URL") || "http://127.0.0.1:8000")
    path = parsed.path || ""

    with true <- parsed.scheme == server.scheme,
         true <- port(parsed) == port(server),
         true <-
           parsed.host == server.host or (host(parsed) in @loopback and host(server) in @loopback),
         true <- String.starts_with?(path, @prefix),
         name when name != "" <- String.replace_prefix(path, @prefix, ""),
         false <- String.contains?(name, "/") do
      URI.decode(name)
    else
      _ -> nil
    end
  end

  defp own_secret_name(_), do: nil

  defp host(%URI{host: host}),
    do: host |> to_string() |> String.trim_leading("[") |> String.trim_trailing("]")

  # urlsplit's port, or the scheme's default (_effective_port). URI.parse
  # fills in the default for http and https already.
  defp port(%URI{port: port}), do: port

  # httpx.get(url, headers=..., timeout=30.0) and raise_for_status().
  defp fetch(url, headers) do
    headers =
      case headers do
        %Object{pairs: pairs} ->
          for {k, v} <- pairs, do: {String.to_charlist(k), String.to_charlist(to_string(v))}

        _ ->
          []
      end

    request = {String.to_charlist(url), [{~c"accept", ~c"*/*"} | headers]}

    http_options = [timeout: 30_000, connect_timeout: 30_000, autoredirect: false]

    case :httpc.request(:get, request, http_options, body_format: :binary) do
      {:ok, {{_, status, _}, headers, body}} when status in 200..299 ->
        content_type = for({k, v} <- headers, to_string(k) == "content-type", do: to_string(v))
        {:ok, text(body, List.first(content_type))}

      {:ok, {{_, status, _}, _, _}} ->
        {:error, {:status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    error -> {:error, error}
  end

  @doc """
  httpx's `response.text`: the body decoded with the Content-Type's
  charset when it is one Python knows, else UTF-8, undecodable bytes
  replaced (`errors="replace"`). Charsets decoded here, under every name
  Python gives them: UTF-8, ASCII, Latin-1, cp1252, UTF-16 and UTF-32;
  any other falls back to UTF-8.
  """
  def text("", _content_type), do: ""

  def text(body, content_type) do
    case codec(charset(content_type)) do
      :ascii ->
        for <<b <- body>>, into: "", do: if(b < 128, do: <<b>>, else: "\uFFFD")

      :latin_1 ->
        :unicode.characters_to_binary(body, :latin1)

      :cp1252 ->
        for <<b <- body>>, into: "" do
          case ActorBox.Tools.FileEditor.cp1252(b) do
            nil -> "\uFFFD"
            cp -> <<cp::utf8>>
          end
        end

      :utf_16 ->
        case body do
          <<0xFF, 0xFE, rest::binary>> -> wide(rest, {:utf16, :little})
          <<0xFE, 0xFF, rest::binary>> -> wide(rest, {:utf16, :big})
          _ -> wide(body, {:utf16, :little})
        end

      :utf_16_le ->
        wide(body, {:utf16, :little})

      :utf_16_be ->
        wide(body, {:utf16, :big})

      :utf_32 ->
        case body do
          <<0xFF, 0xFE, 0, 0, rest::binary>> -> wide(rest, {:utf32, :little})
          <<0, 0, 0xFE, 0xFF, rest::binary>> -> wide(rest, {:utf32, :big})
          _ -> wide(body, {:utf32, :little})
        end

      :utf_32_le ->
        wide(body, {:utf32, :little})

      :utf_32_be ->
        wide(body, {:utf32, :big})

      :utf_8_sig ->
        body |> String.replace_prefix(<<0xEF, 0xBB, 0xBF>>, "") |> String.replace_invalid()

      _ ->
        String.replace_invalid(body)
    end
  end

  # codecs.lookup for the codecs decoded here: the name lower-cased and
  # normalized as encodings.normalize_encoding does (runs of characters
  # other than letters, digits and dots one underscore, none at either
  # end), then found among the codec names and encodings.aliases, as is or
  # with dots as underscores. nil for any other codec.
  @codecs ~w(ascii latin_1 cp1252 utf_8 utf_8_sig utf_16 utf_16_le utf_16_be utf_32 utf_32_le utf_32_be)a
  @aliases %{
    ascii:
      ~w(646 ansi_x3.4_1968 ansi_x3.4_1986 ansi_x3_4_1968 cp367 csascii ibm367 iso646_us iso_646.irv_1991 iso_ir_6 us us_ascii),
    cp1252: ~w(1252 windows_1252),
    latin_1:
      ~w(8859 cp819 csisolatin1 ibm819 iso8859 iso8859_1 iso_8859_1 iso_8859_1_1987 iso_ir_100 l1 latin latin1),
    utf_16: ~w(u16 utf16),
    utf_16_be: ~w(unicodebigunmarked utf_16be),
    utf_16_le: ~w(unicodelittleunmarked utf_16le),
    utf_32: ~w(u32 utf32),
    utf_32_be: ~w(utf_32be),
    utf_32_le: ~w(utf_32le),
    utf_8: ~w(cp65001 u8 utf utf8 utf8_ucs2 utf8_ucs4)
  }
  @names Map.new(
           for(codec <- @codecs, do: {Atom.to_string(codec), codec}) ++
             for({codec, names} <- @aliases, name <- names, do: {name, codec})
         )

  defp codec(nil), do: nil

  defp codec(name) do
    norm =
      name
      |> String.downcase()
      |> String.split(~r/[^a-z0-9.]+/u, trim: true)
      |> Enum.join("_")

    Map.get(@names, norm) || Map.get(@names, String.replace(norm, ".", "_"))
  end

  # email.message's get_content_charset: the charset parameter, unquoted
  # and lower-cased.
  defp charset(nil), do: nil

  defp charset(content_type) do
    content_type
    |> String.split(";")
    |> Enum.drop(1)
    |> Enum.find_value(fn param ->
      case String.split(param, "=", parts: 2) do
        [key, value] ->
          if String.downcase(String.trim(key)) == "charset",
            do: value |> String.trim() |> String.trim("\"") |> String.downcase()

        _ ->
          nil
      end
    end)
  end

  # A UTF-16 or UTF-32 body; what does not decode is replaced as a whole.
  defp wide(body, encoding) do
    case :unicode.characters_to_binary(body, encoding) do
      text when is_binary(text) -> text
      {_, text, _rest} -> text <> "\uFFFD"
    end
  end

  defp state(key) do
    Agent.get(__MODULE__, &Map.get(&1, key, %{exported: [], failed: %{}}))
  end

  defp track(key, name, value) do
    Agent.update(__MODULE__, fn all ->
      state = Map.get(all, key, %{exported: [], failed: %{}})
      exported = List.keystore(state.exported, name, 0, {name, value})
      Map.put(all, key, %{state | exported: exported, failed: Map.delete(state.failed, name)})
    end)
  end

  defp fail(key, name, now) do
    Agent.update(__MODULE__, fn all ->
      state = Map.get(all, key, %{exported: [], failed: %{}})
      Map.put(all, key, %{state | failed: Map.put(state.failed, name, now)})
    end)
  end
end
