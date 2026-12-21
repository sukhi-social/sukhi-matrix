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

# sukhi as the OpenID provider (docs/SUKHI_OIDC.md).
oidc =
  for {key, env, dev_default} <-
        [
          issuer: {"SUKHI_ISSUER", "https://sukhi.social/"},
          client_id: {"SUKHI_CLIENT_ID", "sukhi-matrix"},
          client_secret: {"SUKHI_CLIENT_SECRET", "dev-secret"}
        ]
        |> Enum.map(fn {key, {env, default}} -> {key, env, default} end) do
    value =
      System.get_env(env) ||
        if(config_env() == :prod, do: raise("#{env} is required"), else: dev_default)

    {key, value}
  end

if config_env() == :prod and not String.starts_with?(oidc[:issuer], "https://") do
  raise "SUKHI_ISSUER must be https"
end

config :sukhi_matrix, oidc: oidc

# Application services: a directory of registration files (*.json). Their tokens
# may come from MATRIX_APPSERVICE_<ID>_AS_TOKEN / _HS_TOKEN or `as_token_file`
# (docs/MIGRATION.md, "Application services").
config :sukhi_matrix, appservice_dir: System.get_env("MATRIX_APPSERVICE_DIR")

# The spec has an application service send its token in a header. The old
# `?access_token=` is for one that cannot; a URL is logged by proxies.
if System.get_env("MATRIX_APPSERVICE_QUERY_TOKEN") == "1" do
  config :sukhi_matrix, appservice_query_token: true
end

# Development only: let a registration's url be http.
if config_env() == :dev and System.get_env("MATRIX_ALLOW_HTTP_APPSERVICE") == "1" do
  config :sukhi_matrix, allow_http_appservice: true
end

# Where the API listens, behind a proxy that holds TLS.
if config_env() != :test do
  config :sukhi_matrix, http_port: String.to_integer(System.get_env("PORT") || "4000")
end

# Uploaded files: an S3-compatible bucket, or a directory.
media =
  cond do
    bucket = System.get_env("MATRIX_S3_BUCKET") ->
      s3 =
        for {key, env} <- [
              endpoint: "MATRIX_S3_ENDPOINT",
              access_key_id: "MATRIX_S3_ACCESS_KEY_ID",
              secret_access_key: "MATRIX_S3_SECRET_ACCESS_KEY"
            ] do
          {key, System.get_env(env) || raise("#{env} is required with MATRIX_S3_BUCKET")}
        end

      {:s3, [bucket: bucket, region: System.get_env("MATRIX_S3_REGION") || "us-east-1"] ++ s3}

    dir = System.get_env("MATRIX_MEDIA_DIR") ->
      {:dir, dir}

    config_env() == :prod ->
      raise "MATRIX_S3_BUCKET or MATRIX_MEDIA_DIR is required"

    config_env() == :test ->
      {:dir, Path.join(System.tmp_dir!(), "sukhi-matrix-test-media")}

    true ->
      {:dir, "_media"}
  end

config :sukhi_matrix, media: media
