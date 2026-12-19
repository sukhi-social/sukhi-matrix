# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.Repo.Migrations.AddMediaSourceUrl do
  use Ecto.Migration

  def change do
    alter table(:matrix_media) do
      # where a file copied from sukhi (an avatar) came from
      add :source_url, :text
    end

    create index(:matrix_media, [:source_url])
  end
end
