defmodule ActorBox.Config.Env do
  @moduledoc """
  Reads a typed structure from environment variables with the Python server's
  rules (`openhands/agent_server/env_parser.py`), so one deployment's
  variables configure either server:

    * a model field `f` under key `K` is read from `K_F` (upper case);
    * a list is `K_0`, `K_1`, ... read until the first missing index, or JSON
      in `K` itself (a number means "this many items", each from `K_<i>`);
    * a model or dict may be JSON in `K`, with per-field variables on top;
    * booleans are true for `1` or `TRUE` (any case), anything else is false;
    * an optional field is cleared with `K_IS_NONE=1`.

  Types: `:string`, `:integer`, `:float`, `:boolean`, `:dict`, `{:list, type}`,
  `{:model, [{name, type}]}` and `{:optional, type}`. The result is a JSON-like
  map (string keys) or `:missing`, ready to merge over a config file.
  """

  @type env :: %{optional(String.t()) => String.t()}

  @spec read(term, String.t(), env) :: term | :missing
  def read(:string, key, env), do: Map.get(env, key, :missing)
  def read(:integer, key, env), do: map_present(env, key, &parse_integer/1)
  def read(:float, key, env), do: map_present(env, key, &parse_float/1)
  def read(:boolean, key, env), do: map_present(env, key, &(String.upcase(&1) in ["1", "TRUE"]))

  def read(:dict, key, env) do
    case Map.get(env, key) do
      value when value in [nil, ""] -> :missing
      value -> json_object!(value, key)
    end
  end

  def read({:optional, type}, key, env) do
    none =
      if String.upcase(Map.get(env, key <> "_IS_NONE", "")) in ["1", "TRUE"],
        do: nil,
        else: :missing

    merge(read(type, key, env), none)
  end

  def read({:list, item}, key, env) do
    case Map.fetch(env, key) do
      :error ->
        read_sequential(item, key, env, 0, :missing)

      {:ok, json} ->
        base =
          case JSON.decode!(json) do
            n when is_integer(n) -> List.duplicate(:missing, n)
            list when is_list(list) -> list
          end

        base
        |> Enum.with_index()
        |> Enum.map(fn {value, i} -> merge(value, read(item, "#{key}_#{i}", env)) end)
    end
  end

  def read({:model, fields}, key, env) do
    base =
      case Map.get(env, key) do
        value when value in [nil, ""] -> :missing
        value -> json_object!(value, key)
      end

    Enum.reduce(fields, base, fn {name, type}, acc ->
      field_key = "#{key}_#{String.upcase(to_string(name))}"

      with true <- Enum.any?(Map.keys(env), &String.starts_with?(&1, field_key)),
           value when value != :missing <- read(type, field_key, env) do
        acc = if acc == :missing, do: %{}, else: acc
        Map.update(acc, to_string(name), value, &merge(&1, value))
      else
        _ -> acc
      end
    end)
  end

  defp read_sequential(item, key, env, index, acc) do
    case read(item, "#{key}_#{index}", env) do
      :missing -> acc
      value -> read_sequential(item, key, env, index + 1, append(acc, value))
    end
  end

  defp append(:missing, value), do: [value]
  defp append(list, value), do: list ++ [value]

  @doc """
  Merge `b` over `a` (dicts by key, lists by index). `:missing` keeps the
  other side. A `nil` in `b` keeps `a` unless `none_overrides: true`, which
  is how an environment `_IS_NONE` clears a config-file value.
  """
  def merge(a, b, opts \\ [])
  def merge(:missing, b, _opts), do: b
  def merge(a, :missing, _opts), do: a

  def merge(a, b, opts) when is_map(a) and is_map(b) do
    Enum.reduce(b, a, fn {k, v}, acc -> Map.put(acc, k, merge(Map.get(acc, k), v, opts)) end)
  end

  def merge(a, b, opts) when is_list(a) and is_list(b) do
    {head, tail} = Enum.split(b, length(a))

    a
    |> Enum.with_index()
    |> Enum.map(fn {value, i} ->
      if i < length(head), do: merge(value, Enum.at(head, i), opts), else: value
    end)
    |> Kernel.++(tail)
  end

  def merge(a, nil, opts), do: if(opts[:none_overrides], do: nil, else: a)
  def merge(_a, b, _opts), do: b

  defp map_present(env, key, fun) do
    case Map.fetch(env, key) do
      {:ok, value} -> fun.(value)
      :error -> :missing
    end
  end

  # Python's int(str): surrounding whitespace, a sign, and single underscores
  # between digits. Python also takes non-ASCII decimal digits ("٣"); those
  # are refused here.
  defp parse_integer(value) do
    trimmed = String.trim(value)

    if Regex.match?(~r/\A[+-]?[0-9]+(?:_[0-9]+)*\z/, trimmed),
      do: trimmed |> String.replace("_", "") |> String.to_integer(),
      else: raise(ArgumentError, "not an integer: #{inspect(value)}")
  end

  defp parse_float(value) do
    case Float.parse(value) do
      {float, ""} -> float
      _ -> raise ArgumentError, "not a number: #{inspect(value)}"
    end
  end

  defp json_object!(value, key) do
    case JSON.decode!(value) do
      %{} = map -> map
      _ -> raise ArgumentError, "#{key} must hold a JSON object"
    end
  end
end
