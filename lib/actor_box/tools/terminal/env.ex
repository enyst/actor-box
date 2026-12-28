defmodule ActorBox.Tools.Terminal.Env do
  @moduledoc """
  The terminal's environment (`openhands.tools.terminal.env` and the SDK's
  `sanitized_env`): the server's own environment without the credentials
  the server holds (session keys, the secret key, tracing headers, model
  keys), `AI_AGENT=openhands` unless set, a UTF-8 `LC_CTYPE` when no
  locale names UTF-8 (`ensure_utf8_locale`, which Python applies to its
  own process before building the environment).

  The variables the `erl` launcher sets for the VM itself (`BINDIR`,
  `ROOTDIR`, `EMU`, `PROGNAME`) are left out too: a Python server's shell
  has no such variables.
  """

  @sensitive ~w(SESSION_API_KEY OH_SECRET_KEY LMNR_PROJECT_API_KEY OTEL_HEADERS OTEL_EXPORTER_OTLP_HEADERS OTEL_EXPORTER_OTLP_TRACES_HEADERS)
  @sensitive_prefixes ["OH_SESSION_API_KEYS_"]
  @model_credentials ~w(ACP_LLM_API_KEY ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN AZURE_AD_TOKEN AZURE_API_KEY AZURE_OPENAI_AD_TOKEN AZURE_OPENAI_API_KEY CLAUDE_CODE_OAUTH_TOKEN CODEX_API_KEY CODEX_AUTH_JSON CRITIC_API_KEY GEMINI_API_KEY GOOGLE_API_KEY GOOGLE_APPLICATION_CREDENTIALS_JSON KIMI_API_KEY KIMI_CODE_CONFIG_TOML KIMI_MODEL_API_KEY LLM_API_KEY OH_LLM_API_KEY_REFRESH_HEADERS OH_LLM_API_KEY_REFRESH_URL OPENAI_API_KEY OPENCODE_API_KEY OPENCODE_AUTH_CONTENT OPENROUTER_API_KEY PI_AUTH_JSON)
  @launcher ~w(BINDIR ROOTDIR EMU PROGNAME)

  @doc "`build_terminal_env()` over this process's environment."
  def build do
    env =
      System.get_env()
      |> Map.drop(@launcher)
      |> utf8_locale()
      |> sanitized()

    Map.drop(env, @model_credentials)
  end

  @doc "`sanitized_env()` over this process's environment (the bash service's)."
  def sanitized, do: System.get_env() |> Map.drop(@launcher) |> sanitized()

  defp sanitized(env) do
    env =
      env
      |> Map.drop(@sensitive)
      |> Map.reject(fn {k, _} -> Enum.any?(@sensitive_prefixes, &String.starts_with?(k, &1)) end)

    env =
      if String.trim(Map.get(env, "AI_AGENT", "")) == "",
        do: Map.put(env, "AI_AGENT", "openhands"),
        else: env

    case Map.fetch(env, "LD_LIBRARY_PATH_ORIG") do
      {:ok, ""} -> Map.delete(env, "LD_LIBRARY_PATH")
      {:ok, origin} -> Map.put(env, "LD_LIBRARY_PATH", origin)
      :error -> env
    end
  end

  # ensure_utf8_locale: tmux's own check (TMUX set, or the first non-empty
  # of LC_ALL, LC_CTYPE, LANG names UTF-8); otherwise LC_CTYPE (LC_ALL when
  # set) becomes C.UTF-8.
  defp utf8_locale(env) do
    if utf8?(env) do
      env
    else
      name = if Map.get(env, "LC_ALL", "") != "", do: "LC_ALL", else: "LC_CTYPE"
      Map.put(env, name, "C.UTF-8")
    end
  end

  defp utf8?(env) do
    Map.has_key?(env, "TMUX") or
      Enum.find_value(~w(LC_ALL LC_CTYPE LANG), false, fn name ->
        case Map.get(env, name) do
          value when value not in [nil, ""] ->
            lower = String.downcase(value)
            String.contains?(lower, "utf-8") or String.contains?(lower, "utf8")

          _ ->
            nil
        end
      end)
  end

  @doc """
  `env` as the whole environment of a child process: every variable of
  this process that `env` lacks unset.
  """
  def full(env) do
    unset = for {k, _} <- System.get_env(), not Map.has_key?(env, k), do: {k, nil}
    Enum.to_list(env) ++ unset
  end

  @doc "`process_priority_prefix`: `nice -n 10` unless the env opts out."
  def priority_prefix(env) do
    opted_out =
      env |> Map.get("OH_TERMINAL_PROCESS_PRIORITY", "") |> String.trim() |> String.downcase() ==
        "none"

    case {opted_out, :os.type(), System.find_executable("nice")} do
      {false, {:unix, :linux}, nice} when is_binary(nice) -> [nice, "-n", "10"]
      _ -> []
    end
  end
end
