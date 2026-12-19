# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.Repo.Migrations.CreateMatrixAccounts do
  use Ecto.Migration

  def change do
    create table(:matrix_accounts, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :sub, :text, null: false
      add :localpart, :text, null: false
    end

    create unique_index(:matrix_accounts, [:sub])
    create unique_index(:matrix_accounts, [:localpart])
  end
end
