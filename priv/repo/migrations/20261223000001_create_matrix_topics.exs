# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.Repo.Migrations.CreateMatrixTopics do
  use Ecto.Migration

  # The topic index (docs/MIGRATION.md, "Topics"): one row for each event that
  # starts a topic (an `m.room.message` with `org.sukhi.topic`). It is made
  # from the events and can be made again (`mix sukhi_matrix.topics.rebuild`).
  # `room_id` is in every key so that a column (a server name) can be put
  # before it when rooms are no longer one namespace.
  def change do
    create table(:matrix_topics, primary_key: false) do
      add :room_id, :text, primary_key: true
      add :root_event_id, :text, primary_key: true
      add :topic, :text, null: false
      add :topic_key, :text, null: false
      add :last_event_id, :text, null: false
      add :last_stream, :uuid, null: false
      add :last_ts, :bigint, null: false
      add :last_sender, :text, null: false
      add :message_count, :integer, null: false, default: 1
      add :redacted, :boolean, null: false, default: false
    end

    create index(:matrix_topics, [:room_id, :topic_key])
    create index(:matrix_topics, [:room_id, :last_stream])

    # what a topic's messages are found by: the event they relate to
    execute(
      """
      CREATE INDEX matrix_events_relates_to ON matrix_events
        (room_id, ((pdu->'content'->'m.relates_to'->>'event_id')))
        WHERE event_type = 'm.room.message'
      """,
      "DROP INDEX matrix_events_relates_to"
    )
  end
end
