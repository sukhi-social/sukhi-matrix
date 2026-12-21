# SPDX-License-Identifier: AGPL-3.0-or-later
import Config

config :sukhi_matrix, ecto_repos: [SukhiMatrix.Repo]

config :sukhi_matrix, Oban,
  repo: SukhiMatrix.Repo,
  queues: [federation: 10, appservice: 5],
  plugins: [{Oban.Plugins.Cron, crontab: [{"17 * * * *", SukhiMatrix.Federation.Trim}]}]

# debug logs every query with its values: signing seeds, keys, message content.
if config_env() == :prod do
  config :logger, level: :info
end

if config_env() == :test do
  config :sukhi_matrix, Oban, testing: :manual, plugins: false
  config :sukhi_matrix, SukhiMatrix.Repo, pool: Ecto.Adapters.SQL.Sandbox
  config :logger, level: :warning
  # servers are reached by a function call into a handler a test registers
  config :sukhi_matrix, federation_transport: SukhiMatrix.Federation.Transport.Loopback
  config :sukhi_matrix, federation_req_options: [plug: {Req.Test, SukhiMatrix.Federation}]
  config :sukhi_matrix, federation_allow_private: true
  # each test has its own sukhi: nothing is kept between requests
  config :sukhi_matrix, introspection_ttl_ms: 0
  config :sukhi_matrix, req_options: [plug: {Req.Test, SukhiMatrix.Auth}]
  config :sukhi_matrix, appservice_req_options: [plug: {Req.Test, SukhiMatrix.AppService}]
end
