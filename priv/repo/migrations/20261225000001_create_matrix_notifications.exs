# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.Repo.Migrations.CreateMatrixNotifications do
  use Ecto.Migration

  # What each local user has not read yet, of the events their push rules
  # notify them of (`SukhiMatrix.Notifications`): a row for each user and
  # event, made with the event and gone once it is read. `stream` is the
  # event's record ID, `thread_id` "" for the main timeline.
  def change do
    create table(:matrix_notifications, primary_key: false) do
      add :user_id, :text, primary_key: true
      add :room_id, :text, primary_key: true
      add :event_id, :text, primary_key: true
      add :stream, :uuid, null: false
      add :thread_id, :text, null: false, default: ""
      add :highlight, :boolean, null: false, default: false
    end

    create index(:matrix_notifications, [:user_id, :room_id, :stream])
    # a redacted event is no one's notification
    create index(:matrix_notifications, [:event_id])
  end
end
