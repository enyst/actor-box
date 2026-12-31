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

  Each route also carries its request `body` from the OpenAPI document
  (`nil`, or the media type, component schema and whether it is required).

  The reader routes (`priv/contract/reader_routes.txt`) are the routes a
  read-only token may call; every other route writes.
  """

  @routes_file "priv/contract/routes.json"
  @readers_file "priv/contract/reader_routes.txt"
  @openapi_file "priv/contract/openapi.json"
  @external_resource @routes_file
  @external_resource @readers_file
  @external_resource @openapi_file

  @operations @openapi_file |> File.read!() |> JSON.decode!() |> Map.fetch!("paths")

  # The request body an operation declares: its media type, the component
  # schema it names (nil for an inline schema) and whether it is required.
  # Routes left out of the OpenAPI document (`include_in_schema=False`)
  # whose handler still takes a JSON body.
  hidden_bodies = %{
    {"PATCH", "/api/settings/intelligent-ui"} => %{
      media: "application/json",
      schema: "IntelligentUIUpdate",
      required: true
    },
    # The experimental Projects routes (include_in_schema=False).
    {"POST", "/api/projects"} => %{
      media: "application/json",
      schema: "CreateProjectRequest",
      required: true
    },
    {"PATCH", "/api/projects/{project_id}"} => %{
      media: "application/json",
      schema: "UpdateProjectRequest",
      required: true
    },
    {"POST", "/api/projects/{project_id}/conversations/{conversation_id}/resolve"} => %{
      media: "application/json",
      schema: "ResolveConversationRequest",
      required: false
    },
    {"PUT", "/api/projects/{project_id}/memory/{name}"} => %{
      media: "application/json",
      schema: "WriteMemoryRequest",
      required: true
    },
    {"POST", "/api/projects/{project_id}/artifacts"} => %{
      media: "multipart/form-data",
      schema: nil,
      required: true
    },
    {"POST", "/api/projects/{project_id}/artifacts/from-conversation"} => %{
      media: "application/json",
      schema: "SaveConversationArtifactRequest",
      required: true
    },
    {"PUT", "/api/projects/{project_id}/artifacts/{name}/channel"} => %{
      media: "application/json",
      schema: "SetArtifactChannelRequest",
      required: true
    },
    {"POST", "/api/projects/{project_id}/artifacts/{name}/comments"} => %{
      media: "application/json",
      schema: "NewCommentRequest",
      required: true
    },
    {"POST", "/api/channels"} => %{
      media: "application/json",
      schema: "CreateChannelRequest",
      required: true
    }
  }

  body = fn method, path ->
    with nil <- Map.get(hidden_bodies, {method, path}),
         %{"requestBody" => request_body} <- get_in(@operations, [path, String.downcase(method)]) do
      [{media, %{"schema" => schema}}] = Map.to_list(request_body["content"])

      ref =
        case schema do
          %{"$ref" => "#/components/schemas/" <> name} -> name
          _ -> nil
        end

      %{media: media, schema: ref, required: Map.get(request_body, "required", false)}
    else
      %{media: _} = hidden -> hidden
      _ -> nil
    end
  end

  @parsed @routes_file
          |> File.read!()
          |> JSON.decode!()
          |> Enum.map(fn %{"method" => method, "path" => path, "name" => name} ->
            segments =
              path
              |> String.split("/")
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
              body: body.(method, path)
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
    # Split without trimming, so "/a/" is ["", "a", ""]: a trailing slash
    # is a segment of its own and stays part of a `{name:path}` capture.
    segments = String.split(path, "/")

    Enum.reduce_while(@routes, :not_found, fn route, acc ->
      with {:ok, params} <- match_segments(route.segments, segments, %{}) do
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

  @doc """
  Percent-decode a request path once, as uvicorn does with
  `urllib.parse.unquote`: a `%` not followed by two hex digits stays as it
  is, and bytes that are not UTF-8 become U+FFFD. Routes match the result.
  """
  def decode_path(path) do
    path
    |> percent_decode(<<>>)
    |> String.replace_invalid()
  end

  defp percent_decode(<<?%, h1, h2, rest::binary>>, acc)
       when h1 in ~c"0123456789abcdefABCDEF" and h2 in ~c"0123456789abcdefABCDEF",
       do: percent_decode(rest, <<acc::binary, String.to_integer(<<h1, h2>>, 16)>>)

  defp percent_decode(<<c, rest::binary>>, acc), do: percent_decode(rest, <<acc::binary, c>>)
  defp percent_decode(<<>>, acc), do: acc

  @doc """
  Whether the deferred-init gate covers `route`: every `/api` route but
  `/api/init`, the OpenAI-compatible `/v1` routes, the app-backend bridge and
  every socket. The status routes, `/`, the docs and the document stay open.
  """
  def gated?(%{method: "WS"}), do: true
  def gated?(%{path: "/api/init"}), do: false

  def gated?(%{path: path}),
    do: String.starts_with?(path, ["/api/", "/v1/", "/app-backends/"])

  @doc "Whether a read-only principal may call `route` (see `ActorBox.Access`)."
  def reader_route?(%{method: method, path: path}),
    do: MapSet.member?(@readers, "#{method} #{path}")

  defp http?(method), do: method != "WS"

  defp match_segments([], [], params), do: {:ok, params}

  # `{name:path}` is Starlette's `.*` after the slash before it: the rest of
  # the path as it is, empty or with a trailing slash.
  defp match_segments([{:rest, name}], [_ | _] = rest, params),
    do: {:ok, Map.put(params, name, Enum.join(rest, "/"))}

  # `{name}` is `[^/]+`: one non-empty segment.
  defp match_segments([{:param, name} | t], [value | rest], params) when value != "",
    do: match_segments(t, rest, Map.put(params, name, value))

  defp match_segments([literal | t], [literal | rest], params),
    do: match_segments(t, rest, params)

  defp match_segments(_, _, _), do: :error
end
