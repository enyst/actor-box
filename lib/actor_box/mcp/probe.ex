defmodule ActorBox.MCP.Probe do
  @moduledoc """
  `POST /api/mcp/test` (`mcp_router.test_mcp_server`): connect to one
  candidate MCP server, list its tools, optionally call one tool the caller
  names, and close the connection. Nothing is saved.

  The request is a validated `MCPTestRequest` (`ActorBox.Settings.Model`).
  Its server becomes an `MCPServer`, with encrypted `env` and `headers`
  values decrypted (`with_decrypted_secrets`). Then its `${NAME}`
  references are expanded from the saved secrets and the server's
  environment (`_expand_secret_references`), and the server is probed
  (`_probe_mcp_server`).

  Every failure is a 200 with `ok: false`: `timeout` when the connection
  and listing take longer than the request's `timeout`, `connection` when
  the server cannot be started or reached, and `unknown` for the rest.
  The values substituted for references are masked in the error and in
  the tool's text (`SecretMask`), and errors are also scrubbed of the
  credential shapes `redact_text_secrets` knows.

  Not ported: OAuth servers (501), and the probe's log lines.
  """

  alias ActorBox.MCP.Client
  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Settings.{Model, Validators}

  @mask "<secret-hidden>"
  @min_masked_env 8
  @var ~r/\$\{([a-zA-Z_][a-zA-Z0-9_]*)(?::-([^}]*))?\}/

  @doc """
  Probe `request` (an `MCPTestRequest` model) with `cipher` and
  `get_secret` (a saved secret's value or nil, `{:error, reason}` when the
  store cannot be read): `{:json, status, body}` or `{:unhandled, text}`.
  """
  def run(%Model{} = request, cipher, get_secret) do
    name = Model.get(request, "name")
    spec = Model.get(request, "server")

    if oauth?(spec) do
      {:json, 501,
       %{detail: "Not implemented in actor-box yet: OAuth for MCP servers (POST /api/mcp/test)"}}
    else
      with {:ok, server} <- mcp_server(spec, cipher) do
        values = :ets.new(:mask_values, [:set, :private])

        try do
          expanded(name, server, get_secret, values)
          |> case do
            {:ok, server} -> probe(request, name, server, masker(values))
            other -> other
          end
        after
          :ets.delete(values)
        end
      end
    end
  end

  defp oauth?(%Model{name: "_RemoteMCPServerSpec"} = spec) do
    case Model.get(spec, "auth") do
      %Model{} = auth -> Model.get(auth, "strategy") == "oauth2"
      _ -> false
    end
  end

  defp oauth?(_), do: false

  # `to_mcp_server` then `with_decrypted_secrets`.
  defp mcp_server(%Model{name: "_StdioMCPServerSpec"} = spec, cipher) do
    data =
      PyJSON.object(
        transport: "stdio",
        command: Model.get(spec, "command"),
        args: Model.get(spec, "args"),
        env: Model.get(spec, "env"),
        cwd: Model.get(spec, "cwd")
      )

    validated(data, cipher)
  end

  defp mcp_server(%Model{name: "_RemoteMCPServerSpec"} = spec, cipher) do
    transport = if Model.get(spec, "type") == "shttp", do: "http", else: Model.get(spec, "type")

    data =
      PyJSON.object(
        url: Model.get(spec, "url"),
        transport: transport,
        headers: Model.get(spec, "headers"),
        timeout: Model.get(spec, "timeout"),
        sse_read_timeout: Model.get(spec, "sse_read_timeout"),
        keep_alive: Model.get(spec, "keep_alive")
      )

    data =
      case Model.get(spec, "auth") do
        nil -> data
        auth -> Object.put(data, "auth", Model.dump(auth, :plaintext))
      end

    validated(data, cipher)
  end

  defp validated(data, cipher) do
    case Model.validate("MCPServer", data, %{cipher: cipher}) do
      {:ok, server} ->
        {:ok, Model.dump_non_default(server, :plaintext, [])}

      {:error, {:validation, errors}} ->
        {:json, 200, failure(location_errors(errors, []), "unknown")}

      {:error, {:exception, type, message}} ->
        {:unhandled, "#{type}: #{message}"}

      {:error, {:decryption, message}} ->
        {:unhandled, "SecretDecryptionError: #{message}"}
    end
  end

  ## References

  # `_expand_secret_references`: the server with its references expanded
  # (validated again, as `coerce_mcp_config` does), or a failure.
  defp expanded(name, server, get_secret, values) do
    cache = :ets.new(:secrets, [:set, :private])
    unresolved = :ets.new(:unresolved, [:set, :private])

    try do
      lookup = fn var -> lookup(var, get_secret, cache, values) end
      expanded = expand(server, lookup, unresolved)

      case Model.validate("MCPServer", expanded) do
        {:ok, model} ->
          basic_credential(model, server, values)

          case :ets.tab2list(unresolved) |> Enum.map(&elem(&1, 0)) |> Enum.sort() do
            [] ->
              {:ok, Model.dump(model, :plaintext)}

            names ->
              {:json, 200,
               failure(
                 "No secret named #{Enum.join(names, ", ")} is set. Add it on the Secrets page or correct the reference.",
                 "unknown"
               )}
          end

        {:error, {:validation, errors}} ->
          mask = masker(values)
          {:json, 200, failure(scrub(location_errors(errors, [name]), mask), "unknown")}

        {:error, {:exception, type, message}} ->
          {:unhandled, "#{type}: #{message}"}
      end
    catch
      {:secrets_unreadable, message} ->
        {:json, 200, failure("Could not read the saved secrets: #{message}", "unknown")}
    after
      :ets.delete(cache)
      :ets.delete(unresolved)
    end
  end

  # Pydantic's message would echo the expanded input: locations only.
  defp location_errors(errors, prefix) do
    Enum.map_join(errors, "; ", fn error ->
      Enum.map_join(prefix ++ error.loc, ".", &to_string/1) <> ": " <> error.msg
    end)
  end

  # Secrets, then this process's environment, one store read per name.
  # The values found are masked; an environment value only from 8
  # characters.
  defp lookup(var, get_secret, cache, values) do
    case :ets.lookup(cache, var) do
      [{_, value}] ->
        value

      [] ->
        value =
          case get_secret.(var) do
            {:error, message} -> throw({:secrets_unreadable, message})
            value -> value
          end

        :ets.insert(cache, {var, value})

        cond do
          is_binary(value) and value != "" ->
            :ets.insert(values, {value})

          value == nil ->
            env = System.get_env(var) || ""
            if String.length(env) >= @min_masked_env, do: :ets.insert(values, {env})

          true ->
            :ok
        end

        value
    end
  end

  # expand_variable_references: secrets, the environment, the default;
  # a reference nothing resolves stays as written.
  defp expand(text, lookup, unresolved) when is_binary(text) do
    Regex.replace(@var, text, fn whole, var, default ->
      has_default = String.contains?(whole, ":-")

      case lookup.(var) do
        value when is_binary(value) ->
          value

        nil ->
          case System.get_env(var) do
            nil when has_default ->
              default

            nil ->
              :ets.insert(unresolved, {var})
              whole

            env ->
              env
          end
      end
    end)
  end

  defp expand(%Object{pairs: pairs}, lookup, unresolved),
    do: %Object{
      pairs:
        Enum.map(pairs, fn {k, v} ->
          {expand(k, lookup, unresolved), expand(v, lookup, unresolved)}
        end)
    }

  defp expand(list, lookup, unresolved) when is_list(list),
    do: Enum.map(list, &expand(&1, lookup, unresolved))

  defp expand(other, _lookup, _unresolved), do: other

  # The SDK sends Basic auth as base64(user:password): that form is masked
  # too when a reference changed the credential.
  defp basic_credential(model, server, values) do
    with %Model{name: "MCPBasicAuthCredential"} = auth <- Model.get(model, "auth"),
         password when is_binary(password) <- Model.get(auth, "password"),
         true <- Model.dump_non_default(auth, :plaintext, []) != Object.get(server, "auth") do
      :ets.insert(values, {Base.encode64("#{Model.get(auth, "username")}:#{password}")})
    end
  end

  ## The probe

  defp probe(request, name, server, mask) do
    timeout = Model.get(request, "timeout")

    case Client.start(server) do
      {:ok, pid} ->
        try do
          connected(pid, request, name, timeout, mask)
        after
          Client.close(pid)
        end

      {:error, reason} when is_binary(reason) ->
        {:json, 200, failure(scrub("Client failed to connect: " <> reason, mask), "connection")}

      {:error, reason} ->
        {:json, 200, connect_failure(reason, mask)}
    end
  end

  defp connected(pid, request, name, timeout, mask) do
    task = Task.async(fn -> Client.connect(pid, timeout) end)

    case Task.yield(task, round(timeout * 1000)) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, tools}} ->
        names = Enum.map(tools, &Object.get(&1, "name"))

        case tool_call(pid, Model.get(request, "tool_call"), names, timeout, mask) do
          {:ok, result} ->
            pairs = [ok: true, tools: names] ++ if(result, do: [tool_result: result], else: [])
            {:json, 200, PyJSON.object(pairs)}

          {:error, reason} ->
            {:json, 200, failure(scrub(during_call(reason), mask), "unknown")}
        end

      {:ok, {:error, reason}} ->
        {:json, 200, connect_failure(reason, mask)}

      _ ->
        message =
          "MCP tool listing timed out after #{PyJSON.float_repr(timeout)} seconds.\n" <>
            "MCP servers configured: #{name}\n\n" <>
            "Possible solutions:\n" <>
            "  1. Increase the timeout value (default is 30 seconds)\n" <>
            "  2. Check if the MCP server is running and responding\n" <>
            "  3. Verify network connectivity to the MCP server\n"

        {:json, 200, failure(scrub(message, mask), "timeout")}
    end
  end

  # While connecting, fastmcp's "Client failed to connect" is the SDK's
  # MCPError, reported as its cause; anything else is unexpected.
  defp connect_failure({:connection, _} = reason, mask),
    do: failure(scrub(Client.reason_text(reason), mask), "connection")

  defp connect_failure(reason, mask), do: failure(scrub(during_call(reason), mask), "unknown")

  # `f"{type(exc).__name__}: {exc}"`: the MCP SDK's MCPError, fastmcp's
  # RuntimeError, or the exception itself.
  defp during_call(reason) when is_binary(reason),
    do: if(reason == "", do: "MCPError", else: "MCPError: " <> reason)

  defp during_call({:connection, _} = reason), do: "RuntimeError: " <> Client.reason_text(reason)
  defp during_call({:exception, type, ""}), do: type
  defp during_call({:exception, type, message}), do: "#{type}: #{message}"

  # `_run_tool_call`: an in-band error is data, a timeout an errored
  # result; a JSON-RPC error fails the probe.
  defp tool_call(_pid, nil, _names, _timeout, _mask), do: {:ok, nil}

  defp tool_call(pid, %Model{} = spec, names, timeout, mask) do
    tool = Model.get(spec, "name")

    if tool in names do
      case Client.call_tool(pid, tool, Model.get(spec, "arguments"), timeout) do
        {:ok, result} ->
          text =
            (Object.get(result, "content") || [])
            |> Enum.filter(&(match?(%Object{}, &1) and Object.get(&1, "type") == "text"))
            |> Enum.map_join("\n", &to_string(Object.get(&1, "text")))

          {:ok, PyJSON.object(is_error: Object.get(result, "isError") == true, text: mask.(text))}

        :timeout ->
          {:ok,
           PyJSON.object(
             is_error: true,
             text:
               mask.(
                 "Tool #{Validators.py_repr(tool)} call timed out after #{PyJSON.float_repr(timeout)} seconds"
               )
           )}

        {:error, reason} ->
          {:error, reason}
      end
    else
      available = if names == [], do: "none", else: Enum.join(names, ", ")

      {:ok,
       PyJSON.object(
         is_error: true,
         text:
           mask.(
             "Tool #{Validators.py_repr(tool)} not advertised by server (available: #{available})"
           )
       )}
    end
  end

  defp failure(error, kind), do: PyJSON.object(ok: false, error: error, error_kind: kind)

  ## Masking

  # SecretMask: each value in the forms text can echo it (literal,
  # JSON-escaped, `+` for a space, percent-encoded), longest first.
  defp masker(values) do
    ordered =
      values
      |> :ets.tab2list()
      |> Enum.map(&elem(&1, 0))
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()
      |> Enum.sort_by(&String.length/1, :desc)

    case ordered do
      [] ->
        & &1

      _ ->
        source =
          Enum.map_join(ordered, "|", fn value ->
            for <<c::utf8 <- value>>, into: "", do: char_pattern(<<c::utf8>>)
          end)

        regex = Regex.compile!(source, "u")
        fn text -> if text == "", do: text, else: Regex.replace(regex, text, @mask) end
    end
  end

  defp char_pattern(ch) do
    literal =
      [ch, json_escaped(ch)] ++ if(ch == " ", do: ["+"], else: [])

    encoded = for <<byte <- ch>>, into: "", do: "%" <> Base.encode16(<<byte>>)

    forms =
      (literal |> Enum.uniq() |> Enum.map(&Regex.escape/1) |> Enum.sort()) ++
        ["(?i:#{encoded})"]

    "(?:" <> Enum.join(forms, "|") <> ")"
  end

  # json.dumps(ch)[1:-1], ensure_ascii as Python's default.
  defp json_escaped(ch) do
    ch |> PyJSON.encode_ascii!() |> String.slice(1..-2//1)
  end

  # _error_scrubber: the substituted values, then redact_text_secrets.
  defp scrub(text, mask), do: text |> mask.() |> ActorBox.Redact.text_secrets()
end
