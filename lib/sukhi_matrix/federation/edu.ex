# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Federation.Edu do
  @moduledoc """
  Ephemeral data units between servers: what is not an event of a room.

  Taken in (`take/3`): `m.typing`, `m.receipt`, `m.direct_to_device`,
  `m.device_list_update`, `m.signing_key_update`. Presence and any other
  type are let go. Each is checked against the server it came from: a
  server speaks for its own users, and only for those joined to the room.

  Sent (`typing/3`, `read/5`): to the servers of the room's joined members,
  through `SukhiMatrix.Federation.Outbox`. To-device messages and device
  list changes are sent by `SukhiMatrix.Federation.Keys` and
  `SukhiMatrix.Client.Keys`.
  """

  alias SukhiMatrix.{Repo, Store, Typing, Wake}
  alias SukhiMatrix.Client.Keys, as: ClientKeys
  alias SukhiMatrix.Federation.{Keys, Outbox, Self}
  alias SukhiMatrix.Store.Keys, as: KeyStore
  alias SukhiMatrix.Store.Receipts

  @typing_ms 30_000

  # ── taken in ────────────────────────────────────────────────────────────

  @doc "Take in one EDU that `origin` sent. Anything wrong with it is let go."
  @spec take(String.t(), String.t(), term()) :: :ok
  def take(origin, _me, %{"edu_type" => type, "content" => %{} = content}) when is_binary(type),
    do: edu(origin, type, content)

  def take(_origin, _me, _edu), do: :ok

  defp edu(origin, "m.typing", %{"room_id" => room, "user_id" => user, "typing" => typing})
       when is_binary(room) and is_binary(user) and is_boolean(typing) do
    if member?(origin, room, user) and local_members(room) != [] do
      how = if typing, do: @typing_ms, else: :stop
      :ok = Repo.locked(fn -> Typing.set(room, user, how) end)
      Wake.ring(local_members(room))
    end

    :ok
  end

  defp edu(origin, "m.receipt", %{} = rooms) do
    for {room, %{"m.read" => %{} = users}} <- rooms, {user, data} <- users do
      if is_binary(room) and is_binary(user) and member?(origin, room, user),
        do: receipt(room, user, data)
    end

    :ok
  end

  defp edu(origin, "m.direct_to_device", %{
         "sender" => sender,
         "type" => type,
         "message_id" => id,
         "messages" => %{} = messages
       })
       when is_binary(sender) and is_binary(type) and is_binary(id) do
    txn = "federation/" <> id

    if Self.domain(sender) == origin and not KeyStore.to_device_sent?(sender, txn) do
      ClientKeys.deliver(sender, txn, type, messages)
    end

    :ok
  end

  defp edu(origin, "m.device_list_update", content), do: Keys.device_list_update(origin, content)
  defp edu(origin, "m.signing_key_update", content), do: Keys.signing_key_update(origin, content)
  defp edu(_origin, _type, _content), do: :ok

  defp receipt(room, user, %{"event_ids" => ids} = data) when is_list(ids) do
    meta = data["data"]
    ts = if is_map(meta) and is_integer(meta["ts"]), do: meta["ts"], else: now()
    thread = if is_map(meta) and is_binary(meta["thread_id"]), do: meta["thread_id"], else: ""

    for id <- ids, is_binary(id), %{room_id: ^room} = record <- [Store.event(id)] do
      Receipts.put(room, user, "m.read", thread, id, record.id, ts)
    end

    :ok
  end

  defp receipt(_room, _user, _data), do: :ok

  # a user of `origin`, joined to a room that we hold
  defp member?(origin, room, user),
    do: Self.domain(user) == origin and user in Store.joined_users(room)

  defp local_members(room), do: Enum.filter(Store.joined_users(room), &Self.local_user?/1)

  defp now, do: System.system_time(:millisecond)

  # ── sent ────────────────────────────────────────────────────────────────

  @doc "Our user is (or has stopped) typing in the room."
  @spec typing(String.t(), String.t(), boolean()) :: :ok
  def typing(room_id, user_id, typing?) do
    Outbox.edu(
      Self.default(),
      servers(room_id),
      "m.typing",
      %{"room_id" => room_id, "user_id" => user_id, "typing" => typing?},
      ttl_ms: @typing_ms
    )
  end

  @doc "Our user has read up to `event_id`."
  @spec read(String.t(), String.t(), String.t(), String.t(), integer()) :: :ok
  def read(room_id, user_id, event_id, thread_id, ts) do
    data = if thread_id == "", do: %{"ts" => ts}, else: %{"ts" => ts, "thread_id" => thread_id}

    Outbox.edu(Self.default(), servers(room_id), "m.receipt", %{
      room_id => %{"m.read" => %{user_id => %{"event_ids" => [event_id], "data" => data}}}
    })
  end

  defp servers(room_id) do
    for u <- Store.joined_users(room_id),
        d = Self.domain(u),
        not Self.hosts?(d),
        uniq: true,
        do: d
  end
end
