# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.Repo.Migrations.ThreadsRelationsFilters do
  use Ecto.Migration

  # Events are found by the event they relate to (threads, edits, references,
  # reactions), whatever their type (an encrypted event keeps `m.relates_to`
  # in the clear). It takes the place of the index that was for messages only.
  # And the filters a client posts (`POST /user/{userId}/filter`), which /sync
  # reads for `unread_thread_notifications`.
  def change do
    execute(
      """
      CREATE INDEX matrix_events_relates_to_any ON matrix_events
        (room_id, ((pdu->'content'->'m.relates_to'->>'event_id')))
        WHERE (pdu->'content'->'m.relates_to'->>'event_id') IS NOT NULL
      """,
      "DROP INDEX matrix_events_relates_to_any"
    )

    execute(
      "DROP INDEX matrix_events_relates_to",
      """
      CREATE INDEX matrix_events_relates_to ON matrix_events
        (room_id, ((pdu->'content'->'m.relates_to'->>'event_id')))
        WHERE event_type = 'm.room.message'
      """
    )

    create table(:matrix_filters, primary_key: false) do
      add :user_id, :text, primary_key: true
      add :filter_id, :text, primary_key: true
      add :filter, :map, null: false
    end
  end
end
