defmodule ActorBox.Redact do
  @moduledoc """
  The SDK's `sanitize_dict` (`openhands/sdk/utils/redact.py`): a key whose
  name contains a secret-looking word has its value replaced by
  `"<redacted>"`, and every value under `env`, `environment` or `headers` is
  replaced, structure kept. Used on the inputs a 422 echoes back.
  """

  alias ActorBox.PyJSON.Object

  @secret_words ~w(AUTHORIZATION COOKIE CREDENTIAL KEY PASSWORD SECRET SESSION TOKEN)
  @redact_all ~w(environment env headers)

  @doc "Whether a key name looks like it holds a secret."
  def secret_key?(key) do
    upper = String.upcase(key)
    Enum.any?(@secret_words, &String.contains?(upper, &1))
  end

  @doc "Sanitize a decoded JSON value."
  def sanitize(%Object{pairs: pairs}) do
    %Object{
      pairs:
        Enum.map(pairs, fn {key, value} ->
          cond do
            String.downcase(key) in @redact_all -> {key, redact_all(value)}
            secret_key?(key) -> {key, "<redacted>"}
            true -> {key, sanitize(value)}
          end
        end)
    }
  end

  def sanitize(list) when is_list(list), do: Enum.map(list, &sanitize/1)
  def sanitize(value), do: value

  defp redact_all(%Object{pairs: pairs}),
    do: %Object{pairs: Enum.map(pairs, fn {k, v} -> {k, redact_all(v)} end)}

  defp redact_all(list) when is_list(list), do: Enum.map(list, &redact_all/1)
  defp redact_all(_), do: "<redacted>"
end
