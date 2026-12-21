# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.Repo.Migrations.CreateMatrixOutbox do
  use Ecto.Migration

  # What waits to be sent to another server, in the order it was made: events
  # (kind "pdu", by event_id) and ephemeral events (kind "edu", by body).
  # Written in the same transaction as the event it is about.
  def change do
    create table(:matrix_outbox, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :origin, :text, null: false
      add :destination, :text, null: false
      add :kind, :text, null: false
      add :event_id, :text
      add :edu, :json
      # ms; an edu that has not gone by then is not sent
      add :expires_ms, :bigint
      # set once the row is in a transaction with the other server; kept until it is acknowledged
      add :txn, :text
      add :claimed_at, :bigint
    end

    create index(:matrix_outbox, [:origin, :destination, :id])
  end
end
