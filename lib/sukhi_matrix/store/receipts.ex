# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Store.Receipts do
  @moduledoc """
  The one door to read receipts in the store (`SukhiMatrix.Schema.Receipt`).
  It keeps what it is given: who may send a receipt, and for which event, is
  decided before, by `SukhiMatrix.Client.Ephemeral`.

  A receipt only moves forward: one for an event the room stored before the
  one already kept is not kept. Two at once on the same receipt: the later
  write stands. What it reads is no longer unread, in the same write
  (`SukhiMatrix.Notifications`).
  """

  import Ecto.Query

  alias SukhiMatrix.{Notifications, Repo}
  alias SukhiMatrix.Schema.Receipt

  @doc """
  The receipts in these rooms whose place in the stream is past `since`
  (all of them, `since` nil).
  """
  @spec receipts([String.t()], String.t() | nil) :: [%Receipt{}]
  def receipts([], _since), do: []

  def receipts(room_ids, nil), do: Repo.all(from r in Receipt, where: r.room_id in ^room_ids)

  def receipts(room_ids, since),
    do: Repo.all(from r in Receipt, where: r.room_id in ^room_ids and r.stream > ^since)

  @doc """
  How far `user_id` has read in a room, by thread: `%{thread_id => record ID of
  the event}`, `m.read` or `m.read.private`, whichever is later. `""` is the
  whole room (unthreaded), `"main"` the room's main timeline, an event ID a
  thread. For the user's own use only: a private receipt is shown to no one.
  """
  @spec positions(String.t(), String.t()) :: %{String.t() => String.t()}
  def positions(room_id, user_id) do
    Repo.all(
      from r in Receipt,
        where:
          r.room_id == ^room_id and r.user_id == ^user_id and
            r.receipt_type in ["m.read", "m.read.private"],
        select: {r.thread_id, r.event_at}
    )
    |> Enum.reduce(%{}, fn {thread, at}, acc -> Map.update(acc, thread, at, &max(&1, at)) end)
  end

  @doc """
  How far the user has read a thread: what they read of it, or of the whole
  room (an unthreaded receipt covers every thread), the later. Nil if none.
  """
  @spec position(%{String.t() => String.t()}, String.t()) :: String.t() | nil
  def position(positions, thread) do
    [positions[""], positions[thread]] |> Enum.reject(&is_nil/1) |> Enum.max(fn -> nil end)
  end

  @doc """
  Keep that `user_id` has read up to `event_id` (stored under the record ID
  `event_at`) at `ts`. `:old` when the receipt kept is already as far or
  further on.
  """
  @spec put(String.t(), String.t(), String.t(), String.t(), String.t(), String.t(), integer()) ::
          :ok | :old
  def put(room_id, user_id, type, thread_id, event_id, event_at, ts) do
    Repo.locked(fn ->
      stream = Ecto.UUID.generate(version: 7, precision: :monotonic)

      kept =
        Repo.one(
          from r in Receipt,
            where:
              r.room_id == ^room_id and r.user_id == ^user_id and r.receipt_type == ^type and
                r.thread_id == ^thread_id
        )

      case kept do
        %{event_at: at} when at >= event_at ->
          :old

        nil ->
          attrs = %{
            room_id: room_id,
            user_id: user_id,
            receipt_type: type,
            thread_id: thread_id,
            event_id: event_id,
            event_at: event_at,
            ts: ts,
            stream: stream
          }

          {:ok, _} = Repo.insert(Receipt.changeset(%Receipt{}, attrs))
          Notifications.read(user_id, room_id, thread_id, event_at)

        row ->
          {:ok, _} = Repo.update(Receipt.read_changeset(row, event_id, event_at, ts, stream))
          Notifications.read(user_id, room_id, thread_id, event_at)
      end
    end)
  end
end
