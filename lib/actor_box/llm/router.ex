defmodule ActorBox.LLM.Router do
  @moduledoc """
  The SDK's `RouterLLM` (the base router): an LLM whose calls go to one of
  its routes (`llms_for_routing`, route name to LLM). A manual selection pins
  a route; automatic routing takes the first. Values are plaintext dumps
  (`PyJSON.Object`) of the agent's `llm`; `router?/1` tells one apart.
  """

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  @doc "Whether an LLM dump is a router's."
  def router?(%Object{} = llm), do: Object.has_key?(llm, "llms_for_routing")
  def router?(_), do: false

  @doc "`RouterLLM._validate_route_name`'s message."
  def unknown_route(%Object{} = routes, name) do
    available =
      case routes |> Object.keys() |> Enum.sort() do
        [] -> "none"
        names -> Enum.join(names, ", ")
      end

    "LLM route '#{name}' was not found. Available routes: #{available}"
  end

  @doc "`active_route_name`: the manual route, else the last one chosen."
  def active_route(%Object{} = router) do
    selection = Object.get(router, "selection") || %Object{}

    if Object.get(selection, "mode") == "manual",
      do: Object.get(selection, "manual_route_name"),
      else: Object.get(router, "last_selected_route_name")
  end

  @doc """
  `_select_llm`: `{route_name, llm, router}`, the router with
  `last_selected_route_name` set to the route.
  """
  def select(%Object{} = router) do
    routes = Object.get(router, "llms_for_routing")
    selection = Object.get(router, "selection") || %Object{}

    name =
      if Object.get(selection, "mode") == "manual",
        do: Object.get(selection, "manual_route_name"),
        else: routes |> Object.keys() |> hd()

    {name, Object.get(routes, name), Object.put(router, "last_selected_route_name", name)}
  end

  @doc "`_model_router_status`: the GET answer for any agent LLM dump."
  def status(%Object{} = llm) do
    if router?(llm) do
      routes =
        for {name, route} <- (Object.get(llm, "llms_for_routing") || %Object{}).pairs,
            do: PyJSON.object(name: name, model: Object.get(route, "model"), label: name)

      PyJSON.object(
        enabled: true,
        selection: Object.get(llm, "selection"),
        last_route_name: Object.get(llm, "last_selected_route_name"),
        routes: routes
      )
    else
      PyJSON.object(enabled: false, selection: nil, last_route_name: nil, routes: [])
    end
  end
end
