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
  replaced (`errors="replace"`). Charsets decoded here: UTF-8, ASCII,
  Latin-1, cp1252, UTF-16 and UTF-32; any other falls back to UTF-8.
  """
  def text("", _content_type), do: ""

  def text(body, content_type) do
    case charset(content_type) do
      c when c in ~w(ascii us-ascii 646) ->
        for <<b <- body>>, into: "", do: if(b < 128, do: <<b>>, else: "\uFFFD")

      c when c in ~w(iso-8859-1 iso8859-1 latin-1 latin1 l1 cp819 8859 iso-ir-100 iso_8859-1) ->
        :unicode.characters_to_binary(body, :latin1)

      c when c in ~w(cp1252 windows-1252) ->
        for <<b <- body>>, into: "" do
          case ActorBox.Tools.FileEditor.cp1252(b) do
            nil -> "\uFFFD"
            cp -> <<cp::utf8>>
          end
        end

      c when c in ~w(utf-16 utf16) ->
        case body do
          <<0xFF, 0xFE, rest::binary>> -> wide(rest, {:utf16, :little})
          <<0xFE, 0xFF, rest::binary>> -> wide(rest, {:utf16, :big})
          _ -> wide(body, {:utf16, :little})
        end

      c when c in ~w(utf-16le utf-16-le) ->
        wide(body, {:utf16, :little})

      c when c in ~w(utf-16be utf-16-be) ->
        wide(body, {:utf16, :big})

      c when c in ~w(utf-32 utf32) ->
        case body do
          <<0xFF, 0xFE, 0, 0, rest::binary>> -> wide(rest, {:utf32, :little})
          <<0, 0, 0xFE, 0xFF, rest::binary>> -> wide(rest, {:utf32, :big})
          _ -> wide(body, {:utf32, :little})
        end

      c when c in ~w(utf-32le utf-32-le) ->
        wide(body, {:utf32, :little})

      c when c in ~w(utf-32be utf-32-be) ->
        wide(body, {:utf32, :big})

      "utf-8-sig" ->
        body |> String.replace_prefix(<<0xEF, 0xBB, 0xBF>>, "") |> String.replace_invalid()

      _ ->
        String.replace_invalid(body)
    end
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
