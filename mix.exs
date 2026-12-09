defmodule AshMqtt.MixProject do
  use Mix.Project

  @version "0.1.0"

  def project do
    [
      app: :ash_mqtt,
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      consolidate_protocols: Mix.env() != :test,
      deps: deps(),
      description: description(),
      package: package(),
      aliases: aliases(),
      dialyzer: [
        plt_add_apps: [:mix, :ex_unit, :public_key, :crypto, :ssl, :inets],
        plt_core_path: "priv/plts",
        plt_local_path: "priv/plts",
        list_unused_filters?: true
      ],
      usage_rules: [
        file: "AGENTS.md",
        usage_rules: [:ash, :spark, :igniter, :usage_rules]
      ]
    ]
  end

  def application do
    [
      extra_applications: [:logger, :inets, :ssl, :public_key]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp description do
    "MQTT topics and actions for Ash resources: DSL, broker ACL generation for Mosquitto and EMQX, and an MQTT 5 runtime."
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{}
    ]
  end

  defp aliases do
    [
      format: "format --migrate",
      credo: "credo --strict",
      sobelow: "sobelow --config",
      # GHSA-w4f7-4cxr-rv3c (CVE-2026-43966, header splitting through
      # cowlib's structured-field encoder) lists two affected ranges:
      # cowboy < 2.16.0 and gun < 2.4.0. mix_audit 2.1 checks every
      # range of an advisory against each package it names, so it flags
      # gun 2.8.0 (from the optional emqtt dep) for being < 2.16.0.
      # gun 2.8.0 is outside gun's own range (< 2.4.0) and is not
      # affected; cowboy is not a dependency. Drop the ignore once
      # mix_audit matches ranges per package.
      "deps.audit": "deps.audit --ignore-advisory-ids GHSA-w4f7-4cxr-rv3c"
    ]
  end

  defp deps do
    [
      {:ash, "~> 3.40"},
      {:spark, "~> 2.7"},
      {:jason, "~> 1.4"},
      # Optional: pulled in only when the operator wants the runtime
      # client. The DSL + broker-config generators don't need it.
      # emqtt 1.16.2 (the latest) requires `quicer` 0.2.15 exactly, so
      # quicer stays there although 0.4.x exists.
      {:emqtt, "~> 1.16", optional: true},
      {:igniter, "~> 0.9", optional: true},
      # Optional payload codecs, see AshMqtt.Payload.
      {:cbor, "~> 1.0", optional: true},
      {:arrow, github: "lawik/arrow", branch: "main", optional: true},

      # Dev / test
      # SAT solver for the policies of the test fixtures.
      {:simple_sat, "~> 0.1", only: [:test], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40", only: [:dev], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      {:sobelow, "~> 0.19", only: [:dev, :test], runtime: false},
      {:usage_rules, "~> 1.3", only: [:dev], runtime: false}
    ]
  end
end
