defmodule ActorBox.LLM.Features do
  @moduledoc """
  What the SDK's `LLM` decides from a model name for a request
  (`_model_features()`, `effective_max_output_tokens`,
  `effective_max_input_tokens`, `uses_responses_api()`), as
  `scripts/fixtures/gen_agent_data.py` recorded it from the SDK and LiteLLM
  for the catalog's verified models and `openai/fake-model`.

  A model the recording does not name gets what the SDK decides for an
  unknown OpenAI-compatible model (`openai/fake-model`'s answer: native
  tool calling, `prompt_cache_key`, no reasoning effort, 16384 output
  tokens) when it goes through an OpenAI-compatible endpoint (`openai/`,
  `litellm_proxy/`, or any model with a `base_url`); otherwise nil. A
  `capability_overrides` entry wins over the recording, as in the SDK.
  """

  alias ActorBox.Agent.Data
  alias ActorBox.PyJSON.Object

  @table Data.get("model_features")
  @unknown Object.get(@table, "openai/fake-model")
  @openai_compatible ~w(openai litellm_proxy)

  @doc "The features of an LLM (its plaintext dump), or nil."
  def for_llm(%Object{} = llm) do
    model = Object.get(llm, "model") || ""
    canonical = Object.get(llm, "model_canonical_name")

    base =
      Object.get(@table, canonical || "") || Object.get(@table, model) ||
        if(provider(model) in @openai_compatible or Object.get(llm, "base_url") not in [nil, ""],
          do: @unknown
        )

    if base, do: apply_overrides(base, Object.get(llm, "capability_overrides"))
  end

  @doc "The provider prefix of a model name (`openai/gpt-4o` is `openai`), or nil."
  def provider(model) do
    case String.split(model, "/", parts: 2) do
      [provider, _] -> provider
      _ -> nil
    end
  end

  defp apply_overrides(features, %Object{pairs: pairs}) when pairs != [] do
    Enum.reduce(pairs, features, fn {key, value}, acc ->
      if value != nil and Object.has_key?(acc, key), do: Object.put(acc, key, value), else: acc
    end)
  end

  defp apply_overrides(features, _), do: features

  @doc "The recorded LiteLLM prices of a model name (`get_model_info`), or nil."
  def prices(model) do
    case Object.get(@table, model) do
      %Object{} = features -> Object.get(features, "prices")
      _ -> nil
    end
  end

  @doc "A feature's value."
  def get(features, key), do: Object.get(features, key)
end
