# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.History do
  @moduledoc """
  Which of a room's events a user may read (`m.room.history_visibility`,
  Client-Server API, "Room History Visibility"). What counts is the
  visibility and the user's membership when the event was stored: a room's
  events form one line, so both are read off the changes before it.

  For the user who is joined to the room now: `shared` shows them
  everything.
  """

  alias SukhiMatrix.Store

  @doc "`records` (of one room), less those `user_id` may not read."
  @spec visible([struct()], String.t(), String.t()) :: [struct()]
  def visible([], _room_id, _user_id), do: []

  def visible(records, room_id, user_id) do
    changes = Store.history_changes(room_id, user_id)
    Enum.filter(records, &readable?(&1, changes))
  end

  # A change of visibility, or of the user's own membership, is read if it
  # may be either before it or after it (the spec).
  defp readable?(record, changes) do
    {before, rest} = Enum.split_while(changes, &(&1.id < record.id))
    was = at(before)

    allowed?(was) or
      case rest do
        [%{id: id} = own | _] when id == record.id -> allowed?(apply_change(own, was))
        _ -> false
      end
  end

  defp at(changes), do: Enum.reduce(changes, {"shared", nil}, &apply_change/2)

  defp apply_change(%{event_type: "m.room.history_visibility", pdu: pdu}, {_, membership}),
    do: {pdu["content"]["history_visibility"], membership}

  defp apply_change(%{event_type: "m.room.member", pdu: pdu}, {visibility, _}),
    do: {visibility, pdu["content"]["membership"]}

  defp allowed?({_, "join"}), do: true
  defp allowed?({"joined", _}), do: false
  defp allowed?({"invited", membership}), do: membership == "invite"
  defp allowed?(_shared_or_world_readable), do: true
end
