# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Schema.Room do
  @moduledoc """
  A Matrix room this server takes part in (the `:matrix` addon). Its ID and
  room version never change. It belongs to no one: a room outlives the
  account that made it.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  schema "matrix_rooms" do
    field :room_id, :string
    field :version, :string
    # the Matrix user ID of whoever sent its create event
    field :creator, :string
  end

  def changeset(room, attrs) do
    room
    |> cast(attrs, [:room_id, :version, :creator])
    |> validate_required([:room_id, :version, :creator])
    |> unique_constraint(:room_id, name: "matrix_rooms_room_id_index")
  end
end

defmodule SukhiMatrix.Schema.Event do
  @moduledoc """
  One event of a Matrix room, as it was accepted: `pdu` is the whole event
  (with its `event_id`), the other fields are what it is looked up by. The
  record's id sorts by the time it was stored, so it is the room's stream
  order (`/sync`, `/messages`).

  `txn` is the client's transaction ID (`device_id/txnId`) when a local user
  sent the event: a retried send is answered with the event already made,
  and the sender's own client is told which of its sends this was.

  Only `pdu` changes, when the event is redacted; everything else is final.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  schema "matrix_events" do
    field :event_id, :string
    field :room_id, :string
    field :event_type, :string
    # nil for an event that is not state; "" is a state key like any other
    field :state_key, :string
    field :sender, :string
    field :depth, :integer
    field :pdu, :map
    field :txn, :string
    # the room's state right after this event (`matrix_state_groups`), nil if not known
    field :state_group, :string
    field :kind, :string, default: "timeline"
  end

  def changeset(event, attrs) do
    event
    # "" is a state key, not a blank one
    |> cast(
      attrs,
      [
        :event_id,
        :room_id,
        :event_type,
        :state_key,
        :sender,
        :depth,
        :pdu,
        :txn,
        :state_group,
        :kind
      ],
      empty_values: []
    )
    |> validate_required([:event_id, :room_id, :event_type, :sender, :depth, :pdu])
    |> unique_constraint(:event_id, name: "matrix_events_event_id_index")
  end

  @doc "A redaction: the event's content as its room version keeps it."
  def redact_changeset(event, pdu), do: change(event, pdu: pdu)
end

defmodule SukhiMatrix.Schema.State do
  @moduledoc """
  A room's current state, one record per `{event_type, state_key}`: which
  event holds it now. `membership` is copied out of an `m.room.member` event,
  so "which rooms is this user in" is one lookup.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  schema "matrix_state" do
    field :room_id, :string
    field :event_type, :string
    field :state_key, :string
    field :event_id, :string
    field :membership, :string
  end

  def changeset(state, attrs) do
    state
    # "" is a state key, not a blank one: required means present, not non-empty
    |> cast(attrs, [:room_id, :event_type, :state_key, :event_id, :membership], empty_values: [])
    |> validate_required([:room_id, :event_type, :event_id])
    |> then(&if(get_field(&1, :state_key), do: &1, else: add_error(&1, :state_key, "is missing")))
    |> unique_constraint([:room_id, :event_type, :state_key],
      name: "matrix_state_room_type_key_index"
    )
  end

  @doc "The same state now held by another event."
  def move_changeset(state, event_id, membership),
    do: change(state, event_id: event_id, membership: membership)
end

defmodule SukhiMatrix.Schema.AccountData do
  @moduledoc """
  What a local user's clients keep on the server for themselves (Matrix
  "account data"): one record per `{user_id, room_id, data_type}`, `room_id`
  being "" for the account as a whole. `content` is the client's JSON object.

  `stream` is a UUIDv7 made at each write, from the same clock as the
  records' IDs, so it sorts among the room events' IDs: `/sync` gives the
  account data whose `stream` is past its token. The record's own ID cannot
  serve, as it stays the same when the content changes.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  schema "matrix_account_data" do
    field :user_id, :string
    field :room_id, :string
    field :data_type, :string
    field :content, :map
    field :stream, :string
  end

  def changeset(data, attrs) do
    data
    # "" is the account as a whole, not a blank room
    |> cast(attrs, [:user_id, :room_id, :data_type, :content, :stream], empty_values: [])
    |> validate_required([:user_id, :data_type, :content, :stream])
    |> then(&if(get_field(&1, :room_id), do: &1, else: add_error(&1, :room_id, "is missing")))
    |> unique_constraint([:user_id, :room_id, :data_type],
      name: "matrix_account_data_user_room_type_index"
    )
  end

  @doc "New content, at a new place in the stream."
  def content_changeset(data, content, stream), do: change(data, content: content, stream: stream)
end

defmodule SukhiMatrix.Schema.DeviceKeys do
  @moduledoc """
  A local device's identity keys for end-to-end encryption, as its client
  uploaded them (`device_keys`: the signed JSON object, with the signatures
  others have added since). One record per `{user_id, device_id}`.

  `stream` is a UUIDv7 made at each write, so `/sync` can tell the user's
  contacts that this user's devices changed (`device_lists.changed`).
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  schema "matrix_device_keys" do
    field :user_id, :string
    field :device_id, :string
    field :keys, :map
    field :stream, :string
  end

  def changeset(row, attrs) do
    row
    |> cast(attrs, [:user_id, :device_id, :keys, :stream])
    |> validate_required([:user_id, :device_id, :keys, :stream])
    |> unique_constraint([:user_id, :device_id], name: "matrix_device_keys_user_device_index")
  end

  @doc "New keys, or the same keys with more signatures, at a new place in the stream."
  def keys_changeset(row, keys, stream), do: change(row, keys: keys, stream: stream)
end

defmodule SukhiMatrix.Schema.OneTimeKey do
  @moduledoc """
  One of a local device's one-time keys (`one_time_keys` of
  `/keys/upload`), waiting to be claimed by someone who wants to start an
  encrypted session with the device. Claiming deletes it: each is given
  out once. `value` holds the key as the client sent it, under `"key"` (a
  string or a signed object).
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  schema "matrix_one_time_keys" do
    field :user_id, :string
    field :device_id, :string
    # "signed_curve25519:AAAAHQ": the algorithm, then the key's own ID
    field :key_id, :string
    field :algorithm, :string
    field :value, :map
  end

  def changeset(row, attrs) do
    row
    |> cast(attrs, [:user_id, :device_id, :key_id, :algorithm, :value])
    |> validate_required([:user_id, :device_id, :key_id, :algorithm, :value])
    |> unique_constraint([:user_id, :device_id, :key_id],
      name: "matrix_one_time_keys_user_device_key_index"
    )
  end
end

defmodule SukhiMatrix.Schema.FallbackKey do
  @moduledoc """
  A local device's fallback key for one algorithm: given out when its
  one-time keys run out, and kept (`used` then says so, and the client
  uploads a new one). One record per `{user_id, device_id, algorithm}`.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  schema "matrix_fallback_keys" do
    field :user_id, :string
    field :device_id, :string
    field :algorithm, :string
    field :key_id, :string
    field :value, :map
    field :used, :boolean, default: false
  end

  def changeset(row, attrs) do
    row
    |> cast(attrs, [:user_id, :device_id, :algorithm, :key_id, :value, :used])
    |> validate_required([:user_id, :device_id, :algorithm, :key_id, :value])
    |> unique_constraint([:user_id, :device_id, :algorithm],
      name: "matrix_fallback_keys_user_device_algorithm_index"
    )
  end

  @doc "A new key in its place, not yet given out."
  def replace_changeset(row, key_id, value),
    do: change(row, key_id: key_id, value: value, used: false)

  @doc "Given out once: kept, and marked."
  def used_changeset(row), do: change(row, used: true)
end

defmodule SukhiMatrix.Schema.CrossSigningKey do
  @moduledoc """
  One of a local user's cross-signing keys (`usage` is "master",
  "self_signing" or "user_signing"), as the client uploaded it, with the
  signatures the user's own devices have added since. One record per
  `{user_id, usage}`. `stream` is made at each write, as for device keys.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  schema "matrix_cross_signing_keys" do
    field :user_id, :string
    field :usage, :string
    field :key, :map
    field :stream, :string
  end

  def changeset(row, attrs) do
    row
    |> cast(attrs, [:user_id, :usage, :key, :stream])
    |> validate_required([:user_id, :usage, :key, :stream])
    |> unique_constraint([:user_id, :usage], name: "matrix_cross_signing_keys_user_usage_index")
  end

  @doc "The same key with more signatures, at a new place in the stream."
  def key_changeset(row, key, stream), do: change(row, key: key, stream: stream)
end

defmodule SukhiMatrix.Schema.KeySignature do
  @moduledoc """
  A local user's signature on another user's master key, made with their
  own user-signing key ("I have verified this person"). It is shown only to
  the user who signed: one record per `{signer, user_id, key_id}`, its
  `signatures` in the JSON shape (`{signer => {key_id => signature}}`).
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  schema "matrix_key_signatures" do
    field :signer, :string
    field :user_id, :string
    field :key_id, :string
    field :signatures, :map
    field :stream, :string
  end

  def changeset(row, attrs) do
    row
    |> cast(attrs, [:signer, :user_id, :key_id, :signatures, :stream])
    |> validate_required([:signer, :user_id, :key_id, :signatures, :stream])
    |> unique_constraint([:signer, :user_id, :key_id],
      name: "matrix_key_signatures_signer_user_key_index"
    )
  end

  def signatures_changeset(row, signatures, stream),
    do: change(row, signatures: signatures, stream: stream)
end

defmodule SukhiMatrix.Schema.ToDevice do
  @moduledoc """
  A message from one device to another that is not in any room (Matrix
  "to-device" events: key sharing, verification), waiting for the device
  it is for. `/sync` gives it, marks it with the token it gave it under
  (`delivered`), and deletes it once the device syncs from that token or
  a later one: so a sync whose answer was lost gives it again.

  `txn` is the sender's `device_id/txnId`, so a retried send is not sent
  twice while its messages wait.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  schema "matrix_to_device" do
    field :user_id, :string
    field :device_id, :string
    field :sender, :string
    field :event_type, :string
    field :content, :map
    field :txn, :string
    field :delivered, :string
  end

  def changeset(row, attrs) do
    row
    |> cast(attrs, [:user_id, :device_id, :sender, :event_type, :content, :txn])
    |> validate_required([:user_id, :device_id, :sender, :event_type, :content, :txn])
  end

  @doc "Given to the device under this sync token."
  def delivered_changeset(row, token), do: change(row, delivered: token)
end

defmodule SukhiMatrix.Schema.Receipt do
  @moduledoc """
  How far a local user has read in a room (Matrix receipts): one record per
  `{room_id, user_id, receipt_type, thread_id}`, `thread_id` being "" for a
  receipt on the whole room. `receipt_type` is `m.read` (everyone in the
  room sees it) or `m.read.private` (only its owner does).

  `event_at` is the record ID of the event read, so a receipt only moves
  forward in the room. `stream` is a UUIDv7 made at each write, as account
  data's is: `/sync` gives the receipts whose `stream` is past its token.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  schema "matrix_receipts" do
    field :room_id, :string
    field :user_id, :string
    field :receipt_type, :string
    field :thread_id, :string
    field :event_id, :string
    field :event_at, :string
    field :ts, :integer
    field :stream, :string
  end

  def changeset(row, attrs) do
    row
    # "" is the whole room, not a blank thread
    |> cast(
      attrs,
      [:room_id, :user_id, :receipt_type, :thread_id, :event_id, :event_at, :ts, :stream],
      empty_values: []
    )
    |> validate_required([:room_id, :user_id, :receipt_type, :event_id, :event_at, :ts, :stream])
    |> then(&if(get_field(&1, :thread_id), do: &1, else: add_error(&1, :thread_id, "is missing")))
    |> unique_constraint([:room_id, :user_id, :receipt_type, :thread_id],
      name: "matrix_receipts_room_user_type_thread_index"
    )
  end

  @doc "Read up to a later event, at a new place in the stream."
  def read_changeset(row, event_id, event_at, ts, stream),
    do: change(row, event_id: event_id, event_at: event_at, ts: ts, stream: stream)
end

defmodule SukhiMatrix.Schema.Device do
  @moduledoc """
  The name a local user gave one of their Matrix devices. A device itself
  is a sign-in (an OAuth token granted for it), so only the name is kept
  here, and only once the user has set one: before that, a device goes by
  its app's name.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  schema "matrix_devices" do
    field :user_id, :string
    field :device_id, :string
    field :display_name, :string
  end

  def changeset(row, attrs) do
    row
    |> cast(attrs, [:user_id, :device_id, :display_name])
    |> validate_required([:user_id, :device_id, :display_name])
    |> unique_constraint([:user_id, :device_id], name: "matrix_devices_user_device_index")
  end

  @doc "A new name."
  def name_changeset(row, name), do: change(row, display_name: name)
end

defmodule SukhiMatrix.Schema.Alias do
  @moduledoc """
  A name for a room on this server (Matrix room alias, `#name:server`),
  pointing at its room. `creator` is the user who made it: they may take it
  away, as may anyone with the power to set the room's canonical alias.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  schema "matrix_aliases" do
    field :alias, :string
    field :room_id, :string
    field :creator, :string
  end

  def changeset(row, attrs) do
    row
    |> cast(attrs, [:alias, :room_id, :creator])
    |> validate_required([:alias, :room_id, :creator])
    |> unique_constraint(:alias, name: "matrix_aliases_alias_index")
  end
end

defmodule SukhiMatrix.Schema.PublicRoom do
  @moduledoc """
  A room listed in this server's room directory (`/publicRooms`). Being
  here is the listing: a room taken off the list loses its record.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  schema "matrix_public_rooms" do
    field :room_id, :string
  end

  def changeset(row, attrs) do
    row
    |> cast(attrs, [:room_id])
    |> validate_required([:room_id])
    |> unique_constraint(:room_id, name: "matrix_public_rooms_room_id_index")
  end
end

defmodule SukhiMatrix.Schema.Approval do
  @moduledoc """
  A user's yes, given in sukhi's settings, to replacing their cross-signing
  keys from a Matrix client: good until `until_ms` (Unix ms), and for one
  replacement. Being here is the yes: it is taken away when used
  (`SukhiMatrix.AccountManagement`).
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  schema "matrix_approvals" do
    field :user_id, :string
    field :until_ms, :integer
  end

  def changeset(row, attrs) do
    row
    |> cast(attrs, [:user_id, :until_ms])
    |> validate_required([:user_id, :until_ms])
    |> unique_constraint(:user_id, name: "matrix_approvals_user_id_index")
  end

  @doc "Good for longer."
  def until_changeset(row, until_ms), do: change(row, until_ms: until_ms)
end

defmodule SukhiMatrix.Schema.ServerKey do
  @moduledoc """
  One ed25519 key this server signs Matrix with. Read and written only by
  `SukhiMatrix.ServerKeys`. `signing_seed` is the 32-byte private half.
  """
  use Ecto.Schema

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}

  @type t :: %__MODULE__{}

  schema "matrix_server_keys" do
    field(:key_id, :string)
    field(:signing_seed, :binary, redact: true)
    field(:public_key, :string)
    field(:slot, :string)
    field(:expired_at, :utc_datetime_usec)
    field(:created_at, :utc_datetime_usec, read_after_writes: true)
  end
end

defmodule SukhiMatrix.Schema.Account do
  @moduledoc "A sukhi account (the OIDC `sub`) and the Matrix localpart it holds."
  use Ecto.Schema

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  schema "matrix_accounts" do
    field :sub, :string
    field :localpart, :string
  end
end

defmodule SukhiMatrix.Schema.Media do
  @moduledoc "What is known of a file a user uploaded; its bytes are `SukhiMatrix.Media.Storage`'s."
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  schema "matrix_media" do
    field :media_id, :string
    field :user_id, :string
    field :content_type, :string
    field :filename, :string
    field :size, :integer
    field :source_url, :string
  end

  def changeset(media, attrs) do
    media
    |> cast(attrs, [:media_id, :user_id, :content_type, :filename, :size, :source_url])
    |> validate_required([:media_id, :user_id, :content_type, :size])
    |> unique_constraint(:media_id, name: "matrix_media_media_id_index")
  end
end

defmodule SukhiMatrix.Schema.StateGroup do
  @moduledoc "The state of a room at some point: `[type, state_key, event_id]` triples."
  use Ecto.Schema

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  schema "matrix_state_groups" do
    field :room_id, :string
    field :state, :map
  end
end

defmodule SukhiMatrix.Schema.Extremity do
  @moduledoc "An event of a room that no other event has as a `prev_event` yet."
  use Ecto.Schema

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
  schema "matrix_extremities" do
    field :room_id, :string
    field :event_id, :string
  end
end
