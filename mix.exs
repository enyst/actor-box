defmodule ActorBox.MixProject do
  use Mix.Project

  def project do
    [
      app: :actor_box,
      version: "0.1.0",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps()
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger, :inets, :ssl, :public_key],
      mod: {ActorBox.Application, []}
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      # Pinned by commit while repo.hex.pm is unreachable from the sandbox.
      # Each ref is the commit of the named release tag; see SECURITY.md.
      # 1.16.0
      git_dep(:bandit, "mtrudel/bandit", "f6521dec4554b4fc2546ace3ea91bd14dbc947f4"),
      # 1.6.0
      git_dep(
        :thousand_island,
        "mtrudel/thousand_island",
        "3528889b688742ee533c7bdfe355405874481b72"
      ),
      # 1.20.6
      git_dep(:plug, "elixir-plug/plug", "01382cce66e46457992fc3e97cb664a7957088ba"),
      # 2.2.1
      git_dep(
        :plug_crypto,
        "elixir-plug/plug_crypto",
        "9b36a120e1f43b80113f2efededcbfb79c3cd46c"
      ),
      # 2.0.7
      git_dep(:mime, "elixir-plug/mime", "4bb1ba13040a13b2f5d71bede10a7e3e45fc8e93"),
      # 0.5.4
      git_dep(:websock, "phoenixframework/websock", "9501ec9e1212a5d6c13ae8c53f2f9f363c9b4efb"),
      # 0.7.2
      git_dep(
        :websock_adapter,
        "phoenixframework/websock_adapter",
        "3e0b4599071880f69dd5dfbba5991bed87acb8e4"
      ),
      # 1.1.1
      git_dep(:hpax, "elixir-mint/hpax", "e08307be9dfd6ab51c8a5085e8322ec9f94b0052"),
      # 1.4.3
      git_dep(:telemetry, "beam-telemetry/telemetry", "7f91a90acff2b94716219179b8c5a78ce023f89b")
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp git_dep(app, repo, ref),
    do: {app, git: "https://github.com/#{repo}.git", ref: ref, override: true}
end
