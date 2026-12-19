# SPDX-License-Identifier: AGPL-3.0-or-later
import Config

config :sukhi_matrix, ecto_repos: [SukhiMatrix.Repo]

config :sukhi_matrix, Oban,
  repo: SukhiMatrix.Repo,
  queues: [federation: 10]

if config_env() == :test do
  config :sukhi_matrix, Oban, testing: :manual
  config :sukhi_matrix, SukhiMatrix.Repo, pool: Ecto.Adapters.SQL.Sandbox
  config :logger, level: :warning
  config :sukhi_matrix, req_options: [plug: {Req.Test, SukhiMatrix.Auth}]
end
