defmodule ActorBox.LLM.Responses do
  @moduledoc """
  OpenAI Responses (`POST <base_url>/responses`), which the SDK uses for
  models whose features say `supports_responses_api` (`api_mode: auto`, the
  GPT-5 family): instructions and input items instead of messages,
  `reasoning` with encrypted reasoning items replayed, `store: false`.

  Not implemented yet: the adapter answers `:not_implemented`, which a run
  records as its error. The request and answer shapes belong here, behind
  the same `ActorBox.LLM.Adapter` callbacks as Chat Completions.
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
        "Not implemented in actor-box yet: the OpenAI Responses API (#{ActorBox.PyJSON.Object.get(call.llm, "model")})"
    }
  end
end
