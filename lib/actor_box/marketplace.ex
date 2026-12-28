defmodule ActorBox.Marketplace do
  @moduledoc """
  The SDK's `Marketplace` model (`openhands.sdk.marketplace.types`): a
  manifest listing plugins and standalone skills, read from
  `.plugin/marketplace.json` or `.claude-plugin/marketplace.json`
  (`Marketplace.load`) or from a given JSON file. It is checked as pydantic
  checks the model (types of the known fields, extra fields allowed, an
  author string parsed, a plugin's source object needing its `repo` or
  `url`).

  A marketplace is a map: `name`, `path`, `plugins` and `skills` (lists of
  the entries, each a `PyJSON.Object` as written).
  """

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object
  alias ActorBox.Skills.Paths

  @manifest_dirs [".plugin", ".claude-plugin"]

  @doc """
  `Marketplace.load(dir)`: `{:ok, marketplace}`, `{:not_found, message}`
  (FileNotFoundError) or `{:invalid, message}` (ValueError).
  """
  def load(dir) do
    dir = Paths.resolve(dir)

    manifest =
      Enum.find_value(@manifest_dirs, fn d ->
        path = Path.join([dir, d, "marketplace.json"])
        if File.exists?(path), do: path
      end)

    cond do
      not File.dir?(dir) ->
        {:not_found, "Marketplace directory not found: #{dir}"}

      manifest == nil ->
        {:not_found, "Marketplace manifest not found under #{dir}"}

      true ->
        case read_json(manifest) do
          {:ok, data} -> validate(data, dir)
          :error -> {:invalid, "Invalid JSON in #{manifest}"}
        end
    end
  end

  @doc """
  `Marketplace.model_validate({**data, "path": path})`: `{:ok, marketplace}`
  or `{:invalid, message}`; `{:unhandled, message}` when `data` is not an
  object (`{**data}` raises a TypeError).
  """
  def validate(%Object{} = data, path) do
    with true <- string?(Object.get(data, "name", :missing)) || invalid("name"),
         true <- owner?(Object.get(data, "owner", :missing)) || invalid("owner"),
         true <- optional_string?(Object.get(data, "description")) || invalid("description"),
         true <- metadata?(Object.get(data, "metadata")) || invalid("metadata"),
         {:ok, plugins} <- entries(Object.get(data, "plugins", []), &plugin_entry?/1, "plugins"),
         {:ok, skills} <- entries(Object.get(data, "skills", []), &entry?/1, "skills") do
      {:ok, %{name: Object.get(data, "name"), path: path, plugins: plugins, skills: skills}}
    end
  end

  def validate(data, _path),
    do: {:unhandled, "'#{py_type(data)}' object is not a mapping"}

  defp py_type(v) when is_list(v), do: "list"
  defp py_type(v) when is_binary(v), do: "str"
  defp py_type(v) when is_boolean(v), do: "bool"
  defp py_type(nil), do: "NoneType"
  defp py_type(v) when is_integer(v), do: "int"
  defp py_type(_), do: "float"

  @doc "`json.load(open(path))`: `{:ok, data}` or `:error`."
  def read_json(path) do
    with {:ok, bytes} <- File.read(path),
         true <- String.valid?(bytes) and not String.starts_with?(bytes, "\uFEFF"),
         {:ok, data} <- PyJSON.decode(bytes) do
      {:ok, data}
    else
      _ -> :error
    end
  end

  @doc """
  `marketplace.resolve_plugin_source(entry)`: `{:ok, source, ref, subpath}`
  or `{:error, message}` (a ValueError).
  """
  def resolve_plugin_source(marketplace, entry) do
    case Object.get(entry, "source") do
      %Object{} = source ->
        kind = Object.get(source, "source")
        repo = Object.get(source, "repo")
        url = Object.get(source, "url")

        cond do
          kind == "github" and repo not in [nil, ""] ->
            {:ok, "github:" <> repo, Object.get(source, "ref"), Object.get(source, "path")}

          kind == "url" and url not in [nil, ""] ->
            {:ok, url, Object.get(source, "ref"), Object.get(source, "path")}

          true ->
            {:error,
             "Invalid plugin source for '#{Object.get(entry, "name")}': " <>
               "source type '#{kind}' is missing required field"}
        end

      source ->
        cond do
          String.starts_with?(source, ["/", "~"]) or String.contains?(source, "://") ->
            {:ok, source, nil, nil}

          marketplace.path ->
            # Path(path) / source.lstrip("./"): every leading "." and "/" goes.
            rest = String.replace(source, ~r/\A[.\/]+/, "")
            {:ok, Paths.py(Path.join(marketplace.path, rest)), nil, nil}

          true ->
            {:ok, source, nil, nil}
        end
    end
  end

  @doc "`is_plugin_source(raw_source)`: a source under `./plugins/`."
  def plugin_source?(%Object{} = source),
    do: String.starts_with?(Object.get(source, "path") || "", "plugins/")

  def plugin_source?(source), do: String.starts_with?(source, "./plugins/")

  ## Field checks

  defp invalid(field), do: {:invalid, "invalid marketplace field: #{field}"}

  defp entries(list, check, field) when is_list(list) do
    if Enum.all?(list, check), do: {:ok, list}, else: invalid(field)
  end

  defp entries(_, _check, field), do: invalid(field)

  defp string?(v), do: is_binary(v)
  defp optional_string?(v), do: v == nil or is_binary(v)
  defp optional_strings?(v), do: v == nil or (is_list(v) and Enum.all?(v, &is_binary/1))

  defp owner?(%Object{} = o),
    do: string?(Object.get(o, "name", :missing)) and optional_string?(Object.get(o, "email"))

  defp owner?(_), do: false

  defp metadata?(nil), do: true

  defp metadata?(%Object{} = m),
    do:
      optional_string?(Object.get(m, "description")) and
        optional_string?(Object.get(m, "version"))

  defp metadata?(_), do: false

  # MarketplaceEntry
  defp entry?(%Object{} = e), do: string?(Object.get(e, "source", :missing)) and common?(e)
  defp entry?(_), do: false

  defp common?(e) do
    string?(Object.get(e, "name", :missing)) and
      Enum.all?(~w(description version category homepage), &optional_string?(Object.get(e, &1))) and
      author?(Object.get(e, "author"))
  end

  defp author?(nil), do: true
  defp author?(a) when is_binary(a), do: true

  defp author?(%Object{} = a) do
    is_binary(Object.get(a, "name", "")) and optional_string?(Object.get(a, "email")) and
      optional_string?(Object.get(a, "url"))
  end

  defp author?(_), do: false

  # MarketplacePluginEntry
  defp plugin_entry?(%Object{} = e) do
    common?(e) and plugin_source_ok?(Object.get(e, "source", :missing)) and
      optional_string?(Object.get(e, "entry_command")) and
      bool?(Object.get(e, "strict", true)) and
      Enum.all?(~w(commands agents), &str_or_list?(Object.get(e, &1))) and
      str_or_object?(Object.get(e, "hooks")) and
      Enum.all?(~w(mcpServers lspServers), &servers?(Object.get(e, &1))) and
      Enum.all?(~w(license repository), &optional_string?(Object.get(e, &1))) and
      Enum.all?(~w(keywords tags), &strings_default?(Object.get(e, &1, [])))
  end

  defp plugin_entry?(_), do: false

  defp plugin_source_ok?(s) when is_binary(s), do: true

  defp plugin_source_ok?(%Object{} = s) do
    kind = Object.get(s, "source", :missing)

    is_binary(kind) and
      Enum.all?(~w(repo url ref path), &optional_string?(Object.get(s, &1))) and
      not (kind == "github" and Object.get(s, "repo") in [nil, ""]) and
      not (kind == "url" and Object.get(s, "url") in [nil, ""])
  end

  defp plugin_source_ok?(_), do: false

  # pydantic's lax bool
  defp bool?(v) when is_boolean(v), do: true
  defp bool?(v) when v in [0, 1], do: true

  defp bool?(v) when is_binary(v),
    do: String.downcase(v) in ~w(0 off f false n no 1 on t true y yes)

  defp bool?(v) when is_float(v), do: v in [0.0, 1.0]
  defp bool?(_), do: false

  defp str_or_list?(v), do: is_binary(v) or optional_strings?(v)
  defp str_or_object?(v), do: v == nil or is_binary(v) or is_struct(v, Object)
  defp strings_default?(v), do: is_list(v) and Enum.all?(v, &is_binary/1)

  defp servers?(nil), do: true

  defp servers?(%Object{pairs: pairs}),
    do: Enum.all?(pairs, fn {_, v} -> is_struct(v, Object) end)

  defp servers?(_), do: false
end
