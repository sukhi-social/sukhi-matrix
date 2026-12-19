# SPDX-License-Identifier: AGPL-3.0-or-later
import Config

# sukhi-matrix has its own database; never point this at sukhi-fedi's.
default_url =
  case config_env() do
    :prod -> nil
    env -> "ecto://postgres:postgres@localhost:5432/sukhi_matrix_#{env}"
  end

url =
  System.get_env("DATABASE_URL") || default_url ||
    raise "DATABASE_URL is required"

config :sukhi_matrix, SukhiMatrix.Repo, url: url
