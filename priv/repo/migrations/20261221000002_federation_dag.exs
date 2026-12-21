# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.Repo.Migrations.FederationDag do
  use Ecto.Migration

  def change do
    alter table(:matrix_events) do
      # the state of the room right after this event: a row of matrix_state_groups
      add :state_group, :text
      # "timeline" (in the stream), "outlier" (only for auth), "soft_failed",
      # "history" (fetched from another server, not in the stream)
      add :kind, :text, null: false, default: "timeline"
    end

    create table(:matrix_state_groups, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :room_id, :text, null: false
      # [[type, state_key, event_id], ...]
      add :state, :json, null: false
    end

    create table(:matrix_extremities, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :room_id, :text, null: false
      add :event_id, :text, null: false
    end

    create unique_index(:matrix_extremities, [:room_id, :event_id])
  end
end
