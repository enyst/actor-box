defmodule ActorBox.Contract do
  @moduledoc """
  The Python server's route table (`priv/contract/routes.json`, local mode,
  in registration order) and its matching rules, so unknown paths, wrong
  methods and path parameters behave the same on both servers:

    * routes are tried in order; the first that matches path and method wins;
    * a path that matches with another method answers 405, and `Allow`
      lists every method of the first route whose path matched;
    * `{name}` matches one segment, `{name:path}` the rest of the path;
    * `WS` routes match only WebSocket upgrades.

  The reader routes (`priv/contract/reader_routes.txt`) are the routes a
  read-only token may call; every other route writes.
  """

  @routes_file "priv/contract/routes.json"
  @readers_file "priv/contract/reader_routes.txt"
  @external_resource @routes_file
  @external_resource @readers_file

  @parsed @routes_file
          |> File.read!()
          |> JSON.decode!()
          |> Enum.map(fn %{"method" => method, "path" => path, "name" => name} ->
            segments =
              path
              |> String.split("/", trim: true)
              |> Enum.map(fn
                "{" <> rest ->
                  case String.split(String.trim_trailing(rest, "}"), ":") do
                    [name, "path"] -> {:rest, name}
                    [name] -> {:param, name}
                  end

                literal ->
                  literal
              end)

            %{
              method: method,
              path: path,
              name: name,
              segments: segments,
              trailing_slash?: path != "/" and String.ends_with?(path, "/")
            }
          end)

  # A Python route registered with several methods is one route: a 405 on
  # it lists all of them in `Allow`, as Starlette does.
  @routes Enum.map(@parsed, fn route ->
            allow =
              for r <- @parsed,
                  r.path == route.path and r.name == route.name and r.method != "WS",
                  do: r.method

            Map.put(route, :allow, allow)
          end)

  @readers @readers_file
           |> File.read!()
           |> String.split("\n", trim: true)
           |> MapSet.new()

  @doc "All routes, in matching order."
  def routes, do: @routes

  @doc """
  Match a request. `method` is an HTTP method, or `"WS"` for an upgrade.
  Returns `{:ok, route, params}`, `{:method_not_allowed, methods}` (every
  method of the first route whose path matches) or
  `:not_found`.
  """
  def match(_method, ""), do: :not_found

  def match(method, path) do
    segments = String.split(path, "/", trim: true)
    trailing_slash? = String.ends_with?(path, "/") and path != "/"

    Enum.reduce_while(@routes, :not_found, fn route, acc ->
      with true <- route.trailing_slash? == trailing_slash? or rest_route?(route),
           {:ok, params} <- match_segments(route.segments, segments, %{}) do
        cond do
          route.method == method ->
            {:halt, {:ok, route, params}}

          acc == :not_found and http?(route.method) and http?(method) ->
            {:cont, {:method_not_allowed, route.allow}}

          true ->
            {:cont, acc}
        end
      else
        _ -> {:cont, acc}
      end
    end)
  end

  @doc "Whether a read-only principal may call `route` (see `ActorBox.Access`)."
  def reader_route?(%{method: method, path: path}),
    do: MapSet.member?(@readers, "#{method} #{path}")

  defp rest_route?(route),
    do: match?([_ | _], route.segments) and match?({:rest, _}, List.last(route.segments))

  defp http?(method), do: method != "WS"

  defp match_segments([], [], params), do: {:ok, params}

  defp match_segments([{:rest, name}], rest, params),
    do: {:ok, Map.put(params, name, Enum.join(rest, "/"))}

  defp match_segments([{:param, name} | t], [value | rest], params),
    do: match_segments(t, rest, Map.put(params, name, URI.decode(value)))

  defp match_segments([literal | t], [literal | rest], params),
    do: match_segments(t, rest, params)

  defp match_segments(_, _, _), do: :error
end
