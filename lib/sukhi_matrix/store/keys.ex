# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Store.Keys do
  @moduledoc """
  The one door to what end-to-end encryption keeps in the store: device
  keys, one-time and fallback keys, cross-signing keys and signatures
  (`SukhiMatrix.Schema.DeviceKeys` and the views beside it), and
  to-device messages (`ToDevice`). It writes what it is given: what
  may be kept is decided before, by `SukhiMatrix.Keys` and
  `SukhiMatrix.Client.Keys`.

  Every record that `/sync` must report as changed carries a `stream`, a
  UUIDv7 made at the write, from the same clock as the sync tokens.

  A one-time key is given out once: a claim locks the row it takes and
  skips rows other claims hold, so two claims at once get two keys.
  """

  import Ecto.Query

  alias SukhiMatrix.Repo

  alias SukhiMatrix.Schema.{
    CrossSigningKey,
    DeviceKeys,
    Event,
    FallbackKey,
    KeySignature,
    OneTimeKey,
    State,
    ToDevice
  }

  @doc "A fresh place in the stream."
  @spec stream() :: String.t()
  def stream, do: Ecto.UUID.generate(version: 7, precision: :monotonic)

  # ── device keys ─────────────────────────────────────────────────────────

  @doc """
  The device keys of these users' devices. A device signed out leaves a
  record with no keys (`forget_device/2`), so that the change is seen in
  `/sync`; it is not a device, and is not here.
  """
  @spec device_keys([String.t()]) :: [%DeviceKeys{}]
  def device_keys(user_ids), do: user_ids |> device_key_changes() |> Enum.reject(&gone?/1)

  @doc "Every device-keys record of these users, those of devices signed out too: what `/sync` reports as changed."
  @spec device_key_changes([String.t()]) :: [%DeviceKeys{}]
  def device_key_changes([]), do: []

  def device_key_changes(user_ids),
    do: Repo.all(from d in DeviceKeys, where: d.user_id in ^user_ids)

  @doc "One device's keys, or nil."
  @spec device_keys(String.t(), String.t()) :: %DeviceKeys{} | nil
  def device_keys(user_id, device_id) do
    case device_keys_record(user_id, device_id) do
      nil -> nil
      row -> if gone?(row), do: nil, else: row
    end
  end

  defp device_keys_record(user_id, device_id) do
    Repo.one(from d in DeviceKeys, where: d.user_id == ^user_id and d.device_id == ^device_id)
  end

  defp gone?(%DeviceKeys{keys: keys}), do: keys == %{} or keys == nil

  @doc "Keep `keys` as the device's keys, at a new place in the stream."
  @spec put_device_keys(String.t(), String.t(), map()) :: :ok
  def put_device_keys(user_id, device_id, keys) do
    upsert(
      fn -> device_keys_record(user_id, device_id) end,
      fn s ->
        DeviceKeys.changeset(%DeviceKeys{}, %{
          user_id: user_id,
          device_id: device_id,
          keys: keys,
          stream: s
        })
      end,
      fn row, s -> DeviceKeys.keys_changeset(row, keys, s) end
    )
  end

  @doc """
  Forget a device that was signed out: its one-time and fallback keys and
  the messages waiting for it go, and its device keys are emptied at a new
  place in the stream, so those who share a room with its user see the
  change. A device that never uploaded keys leaves nothing behind.
  """
  @spec forget_device(String.t(), String.t()) :: :ok
  def forget_device(user_id, device_id),
    do: Repo.locked(fn -> drop_device(user_id, device_id) end)

  defp drop_device(user_id, device_id) do
    Repo.delete_all(
      from k in OneTimeKey, where: k.user_id == ^user_id and k.device_id == ^device_id
    )

    Repo.delete_all(
      from f in FallbackKey, where: f.user_id == ^user_id and f.device_id == ^device_id
    )

    Repo.delete_all(
      from m in ToDevice, where: m.user_id == ^user_id and m.device_id == ^device_id
    )

    case device_keys_record(user_id, device_id) do
      nil ->
        :ok

      row ->
        {:ok, _} = Repo.update(DeviceKeys.keys_changeset(row, %{}, stream()))
        :ok
    end
  end

  # ── one-time and fallback keys ──────────────────────────────────────────

  @doc "How many one-time keys the device has left, by algorithm."
  @spec one_time_key_counts(String.t(), String.t()) :: %{String.t() => non_neg_integer()}
  def one_time_key_counts(user_id, device_id) do
    from(k in OneTimeKey,
      where: k.user_id == ^user_id and k.device_id == ^device_id,
      select: k.algorithm
    )
    |> Repo.all()
    |> Enum.frequencies()
  end

  @doc "Which of these one-time key IDs the device has already, with their keys."
  @spec one_time_keys(String.t(), String.t(), [String.t()]) :: %{String.t() => term()}
  def one_time_keys(_user_id, _device_id, []), do: %{}

  def one_time_keys(user_id, device_id, key_ids) do
    from(k in OneTimeKey,
      where: k.user_id == ^user_id and k.device_id == ^device_id and k.key_id in ^key_ids
    )
    |> Repo.all()
    |> Map.new(&{&1.key_id, &1.value["key"]})
  end

  @doc "Keep new one-time keys (`{key_id, algorithm, key}`), in one write."
  @spec add_one_time_keys(String.t(), String.t(), [{String.t(), String.t(), term()}]) ::
          :ok | {:error, term()}
  def add_one_time_keys(_user_id, _device_id, []), do: :ok

  def add_one_time_keys(user_id, device_id, keys) do
    steps =
      for {{key_id, algorithm, key}, i} <- Enum.with_index(keys) do
        attrs = %{
          user_id: user_id,
          device_id: device_id,
          key_id: key_id,
          algorithm: algorithm,
          value: %{"key" => key}
        }

        {:insert, {{:one_time_key, i}, OneTimeKey.changeset(%OneTimeKey{}, attrs)}}
      end

    case Repo.write_batch(steps) do
      {:ok, _} -> :ok
      {:error, step, what} -> {:error, {step, what}}
    end
  end

  @doc """
  Give out one of the device's keys for `algorithm`: a one-time key, which
  is then gone, or else its fallback key, which is kept and marked used.
  `{key_id, key}`, or nil when the device has neither.
  """
  @spec claim(String.t(), String.t(), String.t()) :: {String.t(), term()} | nil
  def claim(user_id, device_id, algorithm) do
    {:ok, claimed} =
      Repo.transaction(fn ->
        one_time =
          Repo.one(
            from k in OneTimeKey,
              where:
                k.user_id == ^user_id and k.device_id == ^device_id and k.algorithm == ^algorithm,
              order_by: [asc: k.id],
              limit: 1,
              lock: "FOR UPDATE SKIP LOCKED"
          )

        case one_time do
          %OneTimeKey{} = key ->
            {:ok, _} = Repo.delete(key)
            {key.key_id, key.value["key"]}

          nil ->
            claim_fallback(user_id, device_id, algorithm)
        end
      end)

    claimed
  end

  defp claim_fallback(user_id, device_id, algorithm) do
    case fallback_key(user_id, device_id, algorithm) do
      nil ->
        nil

      fallback ->
        unless fallback.used, do: {:ok, _} = Repo.update(FallbackKey.used_changeset(fallback))
        {fallback.key_id, fallback.value["key"]}
    end
  end

  @doc "The algorithms whose fallback key the device has not given out yet."
  @spec unused_fallback_types(String.t(), String.t()) :: [String.t()]
  def unused_fallback_types(user_id, device_id) do
    Repo.all(
      from f in FallbackKey,
        where: f.user_id == ^user_id and f.device_id == ^device_id and f.used == false,
        select: f.algorithm
    )
  end

  defp fallback_key(user_id, device_id, algorithm) do
    Repo.one(
      from f in FallbackKey,
        where: f.user_id == ^user_id and f.device_id == ^device_id and f.algorithm == ^algorithm
    )
  end

  @doc "The algorithms the device has a fallback key for."
  @spec fallback_algorithms(String.t(), String.t()) :: [String.t()]
  def fallback_algorithms(user_id, device_id) do
    Repo.all(
      from f in FallbackKey,
        where: f.user_id == ^user_id and f.device_id == ^device_id,
        select: f.algorithm
    )
  end

  @doc "Keep `key` as the device's fallback key for `algorithm`, in place of the one before."
  @spec put_fallback_key(String.t(), String.t(), String.t(), String.t(), term()) :: :ok
  def put_fallback_key(user_id, device_id, algorithm, key_id, key) do
    value = %{"key" => key}

    upsert(
      fn -> fallback_key(user_id, device_id, algorithm) end,
      fn _s ->
        attrs = %{
          user_id: user_id,
          device_id: device_id,
          algorithm: algorithm,
          key_id: key_id,
          value: value
        }

        FallbackKey.changeset(%FallbackKey{}, attrs)
      end,
      fn row, _s -> FallbackKey.replace_changeset(row, key_id, value) end
    )
  end

  # ── cross-signing ───────────────────────────────────────────────────────

  @doc "The cross-signing keys of these users."
  @spec cross_signing_keys([String.t()]) :: [%CrossSigningKey{}]
  def cross_signing_keys([]), do: []

  def cross_signing_keys(user_ids),
    do: Repo.all(from c in CrossSigningKey, where: c.user_id in ^user_ids)

  @doc "A user's cross-signing keys, by usage."
  @spec cross_signing_keys_of(String.t()) :: %{String.t() => %CrossSigningKey{}}
  def cross_signing_keys_of(user_id),
    do: [user_id] |> cross_signing_keys() |> Map.new(&{&1.usage, &1})

  @doc "Keep `key` as the user's cross-signing key of this usage, at a new place in the stream."
  @spec put_cross_signing_key(String.t(), String.t(), map()) :: :ok
  def put_cross_signing_key(user_id, usage, key) do
    upsert(
      fn ->
        Repo.one(from c in CrossSigningKey, where: c.user_id == ^user_id and c.usage == ^usage)
      end,
      fn s ->
        CrossSigningKey.changeset(%CrossSigningKey{}, %{
          user_id: user_id,
          usage: usage,
          key: key,
          stream: s
        })
      end,
      fn row, s -> CrossSigningKey.key_changeset(row, key, s) end
    )
  end

  @doc "Forget the user's cross-signing key of this usage."
  @spec forget_cross_signing_key(String.t(), String.t()) :: :ok
  def forget_cross_signing_key(user_id, usage) do
    Repo.delete_all(from c in CrossSigningKey, where: c.user_id == ^user_id and c.usage == ^usage)
    :ok
  end

  @doc "The signatures `signer` made on other users' master keys, of these users (all, nil)."
  @spec key_signatures(String.t(), [String.t()] | nil) :: [%KeySignature{}]
  def key_signatures(signer, nil),
    do: Repo.all(from s in KeySignature, where: s.signer == ^signer)

  def key_signatures(_signer, []), do: []

  def key_signatures(signer, user_ids),
    do: Repo.all(from s in KeySignature, where: s.signer == ^signer and s.user_id in ^user_ids)

  @doc "Keep `signatures` as `signer`'s on `user_id`'s key `key_id`, at a new place in the stream."
  @spec put_key_signatures(String.t(), String.t(), String.t(), map()) :: :ok
  def put_key_signatures(signer, user_id, key_id, signatures) do
    upsert(
      fn ->
        Repo.one(
          from s in KeySignature,
            where: s.signer == ^signer and s.user_id == ^user_id and s.key_id == ^key_id
        )
      end,
      fn s ->
        attrs = %{
          signer: signer,
          user_id: user_id,
          key_id: key_id,
          signatures: signatures,
          stream: s
        }

        KeySignature.changeset(%KeySignature{}, attrs)
      end,
      fn row, s -> KeySignature.signatures_changeset(row, signatures, s) end
    )
  end

  # ── to-device ───────────────────────────────────────────────────────────

  @doc "Whether `sender` has messages from this transaction waiting still."
  @spec to_device_sent?(String.t(), String.t()) :: boolean()
  def to_device_sent?(sender, txn) do
    Repo.one(
      from m in ToDevice, where: m.sender == ^sender and m.txn == ^txn, limit: 1, select: m.id
    ) != nil
  end

  @doc "Keep to-device messages (each `%{user_id, device_id, event_type, content}`), in one write."
  @spec put_to_device(String.t(), String.t(), [map()]) :: :ok | {:error, term()}
  def put_to_device(_sender, _txn, []), do: :ok

  def put_to_device(sender, txn, messages) do
    steps =
      for {message, i} <- Enum.with_index(messages) do
        attrs = Map.merge(message, %{sender: sender, txn: txn})
        {:insert, {{:to_device, i}, ToDevice.changeset(%ToDevice{}, attrs)}}
      end

    case Repo.write_batch(steps) do
      {:ok, _} -> :ok
      {:error, step, what} -> {:error, {step, what}}
    end
  end

  @doc "Of `sender`'s messages waiting for a device, keep the newest `keep`."
  @spec trim_to_device(String.t(), String.t(), String.t(), pos_integer()) :: :ok
  def trim_to_device(sender, user_id, device_id, keep) do
    older =
      from m in ToDevice,
        where: m.sender == ^sender and m.user_id == ^user_id and m.device_id == ^device_id,
        order_by: [desc: m.id],
        offset: ^keep,
        select: m.id

    Repo.delete_all(from m in ToDevice, where: m.id in subquery(older))
    :ok
  end

  @doc "The messages waiting for a device, oldest first."
  @spec to_device(String.t(), String.t()) :: [%ToDevice{}]
  def to_device(user_id, device_id) do
    Repo.all(
      from m in ToDevice,
        where: m.user_id == ^user_id and m.device_id == ^device_id,
        order_by: [asc: m.id]
    )
  end

  @doc "Mark messages as given under the sync token `token`."
  @spec delivered([%ToDevice{}], String.t()) :: :ok
  def delivered([], _token), do: :ok

  def delivered(messages, token) do
    steps =
      for {m, i} <- Enum.with_index(messages),
          do: {:update, {{:delivered, i}, ToDevice.delivered_changeset(m, token)}}

    {:ok, _} = Repo.write_batch(steps)
    :ok
  end

  @doc "Forget messages the device has had."
  @spec forget_to_device([%ToDevice{}]) :: :ok
  def forget_to_device([]), do: :ok

  def forget_to_device(messages) do
    ids = Enum.map(messages, & &1.id)
    Repo.delete_all(from m in ToDevice, where: m.id in ^ids)
    :ok
  end

  # ── who shares a room ───────────────────────────────────────────────────

  @doc "The users joined to any of these rooms now, each with the room."
  @spec joined_members([String.t()]) :: [{String.t(), String.t()}]
  def joined_members([]), do: []

  def joined_members(room_ids) do
    Repo.all(
      from s in State,
        where:
          s.room_id in ^room_ids and s.event_type == "m.room.member" and s.membership == "join",
        select: {s.room_id, s.state_key}
    )
  end

  @doc """
  The membership events of these rooms stored after the record `since`, as
  `{room_id, user_id, membership, record_id}`.
  """
  @spec member_changes([String.t()], String.t()) :: [
          {String.t(), String.t(), String.t() | nil, String.t()}
        ]
  def member_changes([], _since), do: []

  def member_changes(room_ids, since) do
    from(e in Event,
      where: e.room_id in ^room_ids and e.event_type == "m.room.member" and e.id > ^since
    )
    |> Repo.all()
    |> Enum.map(&{&1.room_id, &1.state_key, get_in(&1.pdu, ["content", "membership"]), &1.id})
  end

  # Insert, or change what is there, at a new place in the stream.
  defp upsert(get, insert, update) do
    Repo.locked(fn ->
      s = stream()

      changeset =
        case get.() do
          nil -> insert.(s)
          row -> update.(row, s)
        end

      {:ok, _} = Repo.insert_or_update(changeset)
      :ok
    end)
  end
end
