defmodule ActorBox.LLM.AnthropicMessages do
  @moduledoc """
  Anthropic Messages (`POST <base_url>/v1/messages`), which LiteLLM uses for
  `anthropic/` models: a top-level `system` with `cache_control` markers,
  `max_tokens`, extended thinking (`thinking`, the interleaved-thinking
  beta header) and tool use blocks.

  Not implemented yet: the adapter answers `:not_implemented`, which a run
  records as its error.
  """

  @behaviour ActorBox.LLM.Adapter

  alias ActorBox.LLM.Error

  @impl true
  def request(call), do: {:error, not_implemented(call)}

  @impl true
  def parse(call, _body), do: {:error, not_implemented(call)}

  @impl true
  def parse_stream(call, _events), do: {:error, not_implemented(call)}

  defp not_implemented(call) do
    %Error{
      kind: :not_implemented,
      message:
        "Not implemented in actor-box yet: the Anthropic Messages API (#{ActorBox.PyJSON.Object.get(call.llm, "model")})"
    }
  end
end
