# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.Repo.Migrations.CreateMatrixTables do
  use Ecto.Migration

  # Matrix JSON is kept as `json`, not `jsonb`: it comes back as it went in,
  # and a `\u0000` in a message body does not make the write fail.

  def change do
    table!(:matrix_server_keys, fn ->
      add :key_id, :text, null: false
      add :signing_seed, :binary, null: false
      add :public_key, :text, null: false
      add :slot, :text
      add :expired_at, :utc_datetime_usec
      add :created_at, :utc_datetime_usec, null: false, default: fragment("now()")
    end)

    create unique_index(:matrix_server_keys, [:key_id])
    create unique_index(:matrix_server_keys, [:slot])

    table!(:matrix_rooms, fn ->
      text!([:room_id, :version, :creator])
    end)

    create unique_index(:matrix_rooms, [:room_id])

    table!(:matrix_events, fn ->
      text!([:event_id, :room_id, :event_type, :sender])
      add :state_key, :text
      add :depth, :bigint, null: false
      add :pdu, :json, null: false
      add :txn, :text
    end)

    create unique_index(:matrix_events, [:event_id])
    create index(:matrix_events, [:room_id, :id])
    create index(:matrix_events, [:room_id, :sender, :txn], where: "txn IS NOT NULL")

    table!(:matrix_state, fn ->
      text!([:room_id, :event_type, :state_key, :event_id])
      add :membership, :text
    end)

    create unique_index(:matrix_state, [:room_id, :event_type, :state_key],
             name: :matrix_state_room_type_key_index
           )

    create index(:matrix_state, [:state_key], where: "event_type = 'm.room.member'")

    table!(:matrix_account_data, fn ->
      text!([:user_id, :room_id, :data_type, :stream])
      add :content, :json, null: false
    end)

    create unique_index(:matrix_account_data, [:user_id, :room_id, :data_type],
             name: :matrix_account_data_user_room_type_index
           )

    table!(:matrix_device_keys, fn ->
      text!([:user_id, :device_id, :stream])
      add :keys, :json, null: false
    end)

    create unique_index(:matrix_device_keys, [:user_id, :device_id],
             name: :matrix_device_keys_user_device_index
           )

    table!(:matrix_one_time_keys, fn ->
      text!([:user_id, :device_id, :key_id, :algorithm])
      add :value, :json, null: false
    end)

    create unique_index(:matrix_one_time_keys, [:user_id, :device_id, :key_id],
             name: :matrix_one_time_keys_user_device_key_index
           )

    table!(:matrix_fallback_keys, fn ->
      text!([:user_id, :device_id, :algorithm, :key_id])
      add :value, :json, null: false
      add :used, :boolean, null: false, default: false
    end)

    create unique_index(:matrix_fallback_keys, [:user_id, :device_id, :algorithm],
             name: :matrix_fallback_keys_user_device_algorithm_index
           )

    table!(:matrix_cross_signing_keys, fn ->
      text!([:user_id, :usage, :stream])
      add :key, :json, null: false
    end)

    create unique_index(:matrix_cross_signing_keys, [:user_id, :usage],
             name: :matrix_cross_signing_keys_user_usage_index
           )

    table!(:matrix_key_signatures, fn ->
      text!([:signer, :user_id, :key_id, :stream])
      add :signatures, :json, null: false
    end)

    create unique_index(:matrix_key_signatures, [:signer, :user_id, :key_id],
             name: :matrix_key_signatures_signer_user_key_index
           )

    table!(:matrix_to_device, fn ->
      text!([:user_id, :device_id, :sender, :event_type, :txn])
      add :content, :json, null: false
      add :delivered, :text
    end)

    create index(:matrix_to_device, [:user_id, :device_id])
    create index(:matrix_to_device, [:sender, :txn])

    table!(:matrix_receipts, fn ->
      text!([:room_id, :user_id, :receipt_type, :thread_id, :event_id, :event_at, :stream])
      add :ts, :bigint, null: false
    end)

    create unique_index(:matrix_receipts, [:room_id, :user_id, :receipt_type, :thread_id],
             name: :matrix_receipts_room_user_type_thread_index
           )

    table!(:matrix_devices, fn ->
      text!([:user_id, :device_id, :display_name])
    end)

    create unique_index(:matrix_devices, [:user_id, :device_id],
             name: :matrix_devices_user_device_index
           )

    table!(:matrix_aliases, fn ->
      text!([:alias, :room_id, :creator])
    end)

    create unique_index(:matrix_aliases, [:alias], name: :matrix_aliases_alias_index)
    create index(:matrix_aliases, [:room_id])

    table!(:matrix_public_rooms, fn ->
      text!([:room_id])
    end)

    create unique_index(:matrix_public_rooms, [:room_id])

    table!(:matrix_approvals, fn ->
      text!([:user_id])
      add :until_ms, :bigint, null: false
    end)

    create unique_index(:matrix_approvals, [:user_id])
  end

  # Every table has a UUIDv7 id the application makes.
  defp table!(name, columns) do
    create table(name, primary_key: false) do
      add :id, :uuid, primary_key: true
      columns.()
    end
  end

  defp text!(names), do: Enum.each(names, &add(&1, :text, null: false))
end
