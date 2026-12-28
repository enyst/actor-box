defmodule ActorBox.Plugins.AgentMCP do
  @moduledoc """
  The Agent Plugins `mcp.json` loader (`plugin/format/agent_plugins_mcp.py`),
  as far as a plugin load shows it on disk: each usable stdio server makes
  sure its plugin's `PLUGIN_DATA` folder exists
  (`<persistence>/plugin-data/<name>-<hash>`, keyed by the resolved plugin
  root). The document and each entry are checked as the vendored
  `mcp-1.0.0.schema.json` and the loader check them; an invalid document
  disables MCP and an invalid entry is skipped, so neither leaves a trace.

  The servers themselves are not built yet: no route answers with them.
  """

  require Logger

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Skills.{Fetch, Paths}

  @schema_url "https://agent-plugins.org/schemas/1.0.0/mcp.schema.json"
  @cwd_pattern ~r/^(?:\.\/|\$\{PLUGIN_ROOT\}(?:\/|$)|\$\{PLUGIN_DATA\}(?:\/|$))/
  @placeholder ~r/\$\{(PLUGIN_ROOT|PLUGIN_DATA)\}/

  @doc "`DEFAULT_PLUGIN_DATA_DIR`: `<persistence>/plugin-data`."
  def data_root, do: Path.join(Paths.persistence_dir(), "plugin-data")

  @doc "`get_plugin_data_dir(plugin_root)`: `get_cache_path(<resolved root>, data_root)`."
  def plugin_data_dir(plugin_root), do: Fetch.cache_path(Paths.resolve(plugin_root), data_root())

  @doc """
  `load_mcp_servers(plugin_dir, plugin_root, plugin_data)`: the names of the
  stdio servers that would load (their `PLUGIN_DATA` created).
  """
  def load(plugin_dir) do
    root = Paths.resolve(plugin_dir)
    path = Path.join(plugin_dir, "mcp.json")

    if File.regular?(path) and Paths.resolves_within?(path, root) do
      case read_document(path) do
        {:ok, %Object{pairs: entries}} ->
          data = plugin_data_dir(root)

          for {name, entry} <- entries,
              stdio_server?(entry, root, data, name, path),
              do: name

        :error ->
          Logger.warning("Disabling MCP for #{plugin_dir}: invalid mcp.json")
          []
      end
    else
      []
    end
  end

  # _read_document: the top level only (`$schema`, `mcpServers`, nothing else).
  defp read_document(path) do
    with {:ok, bytes} <- File.read(path),
         true <- String.valid?(bytes),
         {:ok, %Object{pairs: pairs} = doc} <-
           PyJSON.decode(String.replace_prefix(bytes, "\uFEFF", "")),
         true <- Enum.all?(pairs, fn {k, _} -> k in ["$schema", "mcpServers"] end),
         @schema_url <- Object.get(doc, "$schema"),
         %Object{} = servers <- Object.get(doc, "mcpServers") do
      {:ok, servers}
    else
      _ -> :error
    end
  end

  # _load_server for a stdio entry: the stdioServer schema, the command
  # resolved, the cwd contained, then PLUGIN_DATA created.
  defp stdio_server?(entry, root, data, name, path) do
    with %Object{} <- entry,
         :ok <- stdio_schema(entry),
         :ok <- command_ok(Object.get(entry, "command"), root),
         :ok <- cwd_ok(Object.get(entry, "cwd"), root, data) do
      case File.mkdir_p(data) do
        :ok ->
          true

        {:error, reason} ->
          Logger.warning("Skipping MCP server #{inspect(name)} in #{path}: #{inspect(reason)}")
          false
      end
    else
      _ -> false
    end
  end

  defp stdio_schema(%Object{pairs: pairs} = entry) do
    strings? = &(is_list(&1) and Enum.all?(&1, fn v -> is_binary(v) end))

    env_ok? = fn
      :error ->
        true

      {:ok, %Object{pairs: env}} ->
        Enum.all?(env, fn {k, v} -> k not in ["PLUGIN_ROOT", "PLUGIN_DATA"] and is_binary(v) end)

      _ ->
        false
    end

    ok =
      Enum.all?(pairs, fn {k, _} -> k in ~w(type command args env cwd) end) and
        Object.get(entry, "type") == "stdio" and
        match?(c when is_binary(c) and c != "", Object.get(entry, "command")) and
        (not Object.has_key?(entry, "args") or strings?.(Object.get(entry, "args"))) and
        env_ok?.(Object.fetch(entry, "env")) and
        (not Object.has_key?(entry, "cwd") or
           (is_binary(Object.get(entry, "cwd")) and
              Regex.match?(@cwd_pattern, Object.get(entry, "cwd"))))

    if ok, do: :ok, else: :error
  end

  # _resolve_command: a bare executable name, or a contained `./` path.
  defp command_ok("./" <> rest, root), do: contained(py_join(root, rest), root)

  defp command_ok(command, _root),
    do: if(String.contains?(command, ["/", "\\"]), do: :error, else: :ok)

  # _resolve_cwd
  defp cwd_ok(nil, _root, _data), do: :ok

  defp cwd_ok("./" <> rest, root, data),
    do: contained(py_join(root, expand(rest, root, data)), root)

  defp cwd_ok(cwd, root, data) do
    base = if String.starts_with?(cwd, "${PLUGIN_DATA}"), do: data, else: root
    contained(expand(cwd, root, data), base)
  end

  defp contained(path, root),
    do: if(Paths.resolves_within?(path, root), do: :ok, else: :error)

  # One pass over the two placeholders.
  defp expand(value, root, data) do
    Regex.replace(@placeholder, value, fn
      _, "PLUGIN_ROOT" -> root
      _, "PLUGIN_DATA" -> data
    end)
  end

  # `root / rest`: an absolute `rest` replaces the root.
  defp py_join(_root, "/" <> _ = rest), do: rest
  defp py_join(root, rest), do: Path.join(root, rest)
end
