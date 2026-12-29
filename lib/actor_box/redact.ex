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

  ## redact_text_secrets

  @sensitive_entry ~r/(?<head>(?<kq>\\?["'])[\w-]*(?:key|secret|token|password|authorization)[\w-]*\k<kq>\s*:\s*)(?<q>\\?["'])(?<value>.*?)\k<q>/isu
  @url_param ~r/((?:tavilyApiKey|apiKey|api_key|token|access_token|secret|key)=)[^&\s'")\]]+/iu
  @api_key_literal ~r/\b(sk-(?:or-v1|proj|ant-(?:api|oat)\d{2})-[A-Za-z0-9_-]{20,}|gsk_[A-Za-z0-9]{20,}|hf_[A-Za-z0-9]{20,}|tgp_v1_[A-Za-z0-9_-]{20,}|ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|ghu_[A-Za-z0-9]{20,}|ghs_[A-Za-z0-9]{20,}|gho_[A-Za-z0-9]{20,}|sk-oh-[A-Za-z0-9_-]{10,}|ctx7sk-[A-Za-z0-9_-]{10,}|cla_[A-Za-z0-9_-]{20,}|sntryu_[A-Za-z0-9]{10,}|lin_api_[A-Za-z0-9]{10,}|tvly-[A-Za-z0-9_-]{10,}|ATATT3x[A-Za-z0-9_-]{10,}|xoxb-[A-Za-z0-9_-]{20,}|xoxp-[A-Za-z0-9_-]{20,}|Bearer\s+[A-Za-z0-9_.-]{20,})/u

  @doc """
  The SDK's `redact_text_secrets`: `api_key='...'`, quoted entries whose
  key names a key, secret, token, password or authorization, secret-looking
  URL query parameters, and bare API key literals of the common providers,
  each replaced by `<redacted>`.
  """
  def text_secrets(text) do
    text = Regex.replace(~r/api_key='[^']*'/u, text, "api_key='<redacted>'")
    text = Regex.replace(~r/api_key="[^"]*"/u, text, ~s(api_key="<redacted>"))

    text =
      Regex.replace(@sensitive_entry, text, fn _whole, head, _kq, q, _value ->
        head <> q <> "<redacted>" <> q
      end)

    text = Regex.replace(@url_param, text, "\\1<redacted>")
    Regex.replace(@api_key_literal, text, "<redacted>")
  end
end
