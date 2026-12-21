# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.Repo.Migrations.CreateMatrixRemoteKeys do
  use Ecto.Migration

  def change do
    create table(:matrix_remote_keys, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :server_name, :text, null: false
      # the key document the server signed, as it was verified
      add :document, :json, null: false
      add :valid_until_ts, :bigint, null: false
      add :fetched_at, :bigint, null: false
    end

    create unique_index(:matrix_remote_keys, [:server_name])
  end
end
