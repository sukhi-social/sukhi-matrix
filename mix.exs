# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.MixProject do
  use Mix.Project

  def project do
    [
      app: :sukhi_matrix,
      version: "0.1.0",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      aliases: aliases()
    ]
  end

  def application do
    [extra_applications: [:logger], mod: {SukhiMatrix.Application, []}]
  end

  def cli, do: [preferred_envs: [test: :test]]

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:ecto_sql, "~> 3.11"},
      {:postgrex, "~> 0.18"},
      {:oban, "~> 2.18"},
      {:plug, "~> 1.16"},
      {:bandit, "~> 1.5"},
      {:req, "~> 0.5"},
      # Canonical JSON, signatures, hashes, redaction, auth rules.
      # Same pin as sukhi-fedi; see docs/MATRIX_POLYJUICE_PLAN.ja.md.
      {:polyjuice_util,
       git: "https://gitlab.com/polyjuice/polyjuice_util.git",
       ref: "2029730c33d876eb728a599ec5436492ca5b0300"}
    ]
  end

  defp aliases do
    [test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]]
  end
end
