# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.Repo.Migrations.CreateMatrixMedia do
  use Ecto.Migration

  def change do
    create table(:matrix_media, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :media_id, :text, null: false
      add :user_id, :text, null: false
      add :content_type, :text, null: false
      add :filename, :text
      add :size, :bigint, null: false
    end

    create unique_index(:matrix_media, [:media_id])
    # a user's files, for when their account goes
    create index(:matrix_media, [:user_id])
  end
end
