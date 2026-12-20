# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.HistoryTest do
  # Who reads what of a room's past.
  use SukhiMatrix.DataCase, async: false

  alias SukhiMatrix.{Client, ServerKeys}
  alias SukhiMatrix.Auth

  @alice %Auth{user_id: "@alice:sukhi.social", device_id: "A", sub: "sub"}
  @bob %Auth{user_id: "@bob:sukhi.social", device_id: "B", sub: "sub"}

  setup do
    :persistent_term.put({ServerKeys, :keys}, %{current: ServerKeys.new_key(), old: []})
    on_exit(fn -> ServerKeys.forget() end)
  end

  defp say(room_id, text) do
    {200, _} = Client.send_event(@alice, room_id, "m.room.message", text, %{"body" => text})
  end

  defp bodies(events), do: for(%{"content" => %{"body" => b}} <- events, do: b)

  # alice talks before the invite, between it and the join, and after
  defp seen(visibility) do
    {200, %{"room_id" => room_id}} = Client.create_room(@alice, %{})

    {200, _} =
      Client.put_state(@alice, room_id, "m.room.history_visibility", "", %{
        "history_visibility" => visibility
      })

    {200, %{"next_batch" => since}} = Client.sync(@bob, %{})
    say(room_id, "before")
    {200, _} = Client.invite(@alice, room_id, %{"user_id" => @bob.user_id})
    say(room_id, "invited")
    {200, _} = Client.join(@bob, room_id)
    say(room_id, "joined")

    {200, %{"chunk" => back}} = Client.messages(@bob, room_id, %{"limit" => "100"})

    {200, %{"chunk" => forward}} =
      Client.messages(@bob, room_id, %{"dir" => "f", "limit" => "100"})

    {200, initial} = Client.sync(@bob, %{})
    {200, since_then} = Client.sync(@bob, %{"since" => since})

    timeline = fn sync -> bodies(sync["rooms"]["join"][room_id]["timeline"]["events"]) end
    all = Enum.reverse(bodies(back))
    assert bodies(forward) == all
    assert timeline.(initial) == all
    assert timeline.(since_then) == all
    all
  end

  test "a newcomer reads only what the room's history visibility lets them" do
    assert seen("joined") == ["joined"]
    assert seen("invited") == ["invited", "joined"]
    assert seen("shared") == ["before", "invited", "joined"]
    assert seen("world_readable") == ["before", "invited", "joined"]
  end

  test "what was said while a member stays readable after coming back" do
    {200, %{"room_id" => room_id}} = Client.create_room(@alice, %{"preset" => "public_chat"})

    {200, _} =
      Client.put_state(@alice, room_id, "m.room.history_visibility", "", %{
        "history_visibility" => "joined"
      })

    {200, _} = Client.join(@bob, room_id)
    say(room_id, "first stay")
    {200, _} = Client.leave(@bob, room_id)
    say(room_id, "away")
    {200, _} = Client.join(@bob, room_id)

    {200, %{"chunk" => chunk}} = Client.messages(@bob, room_id, %{"limit" => "100"})
    assert bodies(chunk) == ["first stay"]
  end
end
