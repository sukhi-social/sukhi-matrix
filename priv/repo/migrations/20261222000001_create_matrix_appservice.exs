# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.Repo.Migrations.CreateMatrixAppservice do
  use Ecto.Migration

  # The users an application service made (`POST /register`), and the events
  # that wait to be sent to it, in the order they were made. An event's rows
  # are written in the same transaction as the event.
  def change do
    create table(:matrix_appservice_users, primary_key: false) do
      add :user_id, :text, primary_key: true
      add :appservice, :text, null: false
      add :displayname, :text
      add :avatar_url, :text
      add :created_at, :utc_datetime_usec, null: false, default: fragment("now()")
    end

    create index(:matrix_appservice_users, [:appservice])

    create table(:matrix_appservice_outbox, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :appservice, :text, null: false
      add :event_id, :text, null: false
      # set once the batch has a transaction ID; kept until the service answers 200
      add :txn, :text
      add :claimed_at, :bigint
      add :attempts, :integer, null: false, default: 0
      # a short word for why the last try failed (never a body or a token)
      add :last_error, :text
    end

    create index(:matrix_appservice_outbox, [:appservice, :id])
  end
end
