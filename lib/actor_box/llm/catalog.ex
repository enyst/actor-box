defmodule ActorBox.LLM.Catalog do
  @moduledoc """
  The LLM catalog routes of the Python server's `llm_router.py`:
  LiteLLM's providers, its models (optionally filtered by provider) and the
  curated verified models, from `priv/python/llm_catalog.json`
  (`scripts/fixtures/gen_llm_catalog.py`).

  The snapshot is taken with LiteLLM's bundled model-cost map. A Python
  server with network access fetches LiteLLM's live map at start instead,
  so its `/api/llm/models` can list more (or other) models than this
  snapshot until it is regenerated.
  """

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  @source "priv/python/llm_catalog.json"
  @external_resource @source
  {:ok, data} = PyJSON.decode(File.read!(@source))
  @providers Object.get(data, "providers")
  @provider_set MapSet.new(@providers)
  @models Object.get(data, "models")
  @verified Object.get(data, "verified")
  @verified_sets Map.new(@verified.pairs, fn {k, v} -> {k, MapSet.new(v)} end)
  @codex Object.get(data, "openai_codex_models")

  def providers, do: @providers
  def verified, do: @verified
  def codex_models, do: @codex

  @doc "`GET /api/llm/providers`."
  def providers_response, do: {:json, 200, PyJSON.object(providers: @providers)}

  @doc "`GET /api/llm/models/verified`."
  def verified_response, do: {:json, 200, PyJSON.object(models: @verified)}

  @doc "`GET /api/llm/models`, `provider` the query value or nil."
  def models_response(provider), do: {:json, 200, PyJSON.object(models: models(provider))}

  @doc """
  `list_models`: every model, or those of `provider`: the ones whose
  prefix is that provider, and its verified ids unless they resolve to
  another provider. Sorted and unique.
  """
  def models(nil), do: @models

  def models(provider) do
    verified = Map.get(@verified_sets, provider, MapSet.new())

    Enum.filter(@models, fn model ->
      {model_provider, _, _} = extract_model_and_provider(model)

      model_provider == provider or
        (MapSet.member?(verified, model) and
           not (String.contains?(model, "/") and model_provider != "" and
                  model_provider != provider))
    end)
  end

  @doc "`_extract_model_and_provider`: `{provider, model_id, separator}`."
  def extract_model_and_provider(model) do
    {separator, split} =
      case String.split(model, "/") do
        [_] ->
          split = String.split(model, ".")
          if version_split?(split), do: {".", [model]}, else: {".", split}

        split ->
          {"/", split}
      end

    case split do
      [single] ->
        case Enum.find(@verified.pairs, fn {_p, models} -> single in models end) do
          {provider, _} -> {provider, single, "/"}
          nil -> {"", model, ""}
        end

      [provider | rest] ->
        if MapSet.member?(@provider_set, provider),
          do: {provider, Enum.join(rest, separator), separator},
          else: {"", model, ""}
    end
  end

  # _split_is_actually_version: "gpt-4.5" split on "." is a version.
  defp version_split?([_, <<c, _::binary>> | _]) when c in ?0..?9, do: true
  defp version_split?(_), do: false
end
