defmodule ActorBox.Agent.Data do
  @moduledoc """
  What the SDK's agent puts in front of the model, recorded from the SDK by
  `scripts/fixtures/gen_agent_data.py` into `priv/python/agent_data.json`:
  the system prompt's section texts, the model prompt-spec patterns, every
  tool definition the server can resolve (as the `SystemPromptEvent` stores
  it and as a Chat Completions request declares it), and the model features
  `LLM` decides from a model name.
  """

  alias ActorBox.PyJSON
  alias ActorBox.PyJSON.Object

  @path "priv/python/agent_data.json"
  @external_resource @path
  {:ok, data} = PyJSON.decode(File.read!(@path))
  @data data

  @doc "The whole record."
  def all, do: @data

  @doc "A top-level entry (`prompt`, `tools`, `model_features`, ...)."
  def get(key), do: Object.get(@data, key)

  @doc "The working-directory marker the tool texts carry."
  def working_dir_marker, do: Object.get(@data, "working_dir")
end
