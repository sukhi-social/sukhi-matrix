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

# sukhi's domain. It is in every Matrix ID and signature: never change it.
server_name =
  System.get_env("MATRIX_SERVER_NAME") ||
    if(config_env() == :prod, do: raise("MATRIX_SERVER_NAME is required"), else: "sukhi.social")

config :sukhi_matrix,
  server_name: server_name,
  matrix_sara_bin: System.get_env("MATRIX_SARA_BIN")
