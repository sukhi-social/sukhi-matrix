# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.NotificationsTest do
  # What /sync says is unread: kept with each event, gone once it is read.
  use SukhiMatrix.DataCase, async: false

  alias SukhiMatrix.{Auth, Client, Notifications, Room}
  alias SukhiMatrix.Client.{AccountData, Ephemeral}

  @alice_id "@alice:sukhi.social"
  @bob_id "@bob:sukhi.social"
  @carol_id "@carol:sukhi.social"
  @alice %Auth{user_id: @alice_id, device_id: "A", sub: "alice"}
  @bob %Auth{user_id: @bob_id, device_id: "B", sub: "bob"}
  @carol %Auth{user_id: @carol_id, device_id: "C", sub: "carol"}
  @by_thread ~s({"room": {"timeline": {"unread_thread_notifications": true}}})

  setup do
    {:ok, room} = Room.create(@alice_id, version: "11", preset: "public_chat")
    member(room, @bob_id, "join")
    member(room, @carol_id, "join")
    %{room: room}
  end

  defp submit(room, sender, type, content, extra \\ %{}) do
    fields = %{"type" => type, "sender" => sender, "content" => content}
    {:ok, id} = Room.submit(room, Map.merge(fields, extra))
    id
  end

  defp member(room, user, membership),
    do: submit(room, user, "m.room.member", %{"membership" => membership}, %{"state_key" => user})

  defp say(room, sender, body, more \\ %{}) do
    content = Map.merge(%{"msgtype" => "m.text", "body" => body}, more)
    submit(room, sender, "m.room.message", content)
  end

  defp relates(type, id), do: %{"m.relates_to" => %{"rel_type" => type, "event_id" => id}}

  defp sync(who, room, query \\ %{}) do
    {200, body} = Client.sync(who, query)
    body["rooms"]["join"][room]
  end

  # {unread, highlights} of the room
  defp unread(who, room, query \\ %{}), do: pair(sync(who, room, query)["unread_notifications"])

  # the same of the main timeline and of each thread
  defp by_thread(who, room) do
    joined = sync(who, room, %{"filter" => @by_thread})
    threads = joined["unread_thread_notifications"] || %{}
    {pair(joined["unread_notifications"]), Map.new(threads, fn {id, c} -> {id, pair(c)} end)}
  end

  defp pair(%{"notification_count" => n, "highlight_count" => h}), do: {n, h}

  test "others' messages count, by the push rules, until they are read", %{room: room} do
    assert unread(@alice, room) == {0, 0}

    one = say(room, @bob_id, "hello")
    say(room, @bob_id, "alice, are you there?")
    say(room, @bob_id, "beep", %{"msgtype" => "m.notice"})
    last = say(room, @carol_id, "hi")

    assert unread(@alice, room) == {3, 1}
    # bob's own are not his to read; what came after them is
    assert unread(@bob, room) == {1, 0}

    assert {200, _} = Ephemeral.receipt(@alice, room, "m.read", one, %{})
    assert unread(@alice, room) == {2, 1}
    # an older receipt brings nothing back
    assert {200, _} = Ephemeral.receipt(@alice, room, "m.read.private", one, %{})
    assert unread(@alice, room) == {2, 1}
    assert {200, _} = Ephemeral.receipt(@alice, room, "m.read.private", last, %{})
    assert unread(@alice, room) == {0, 0}
    assert unread(@bob, room) == {1, 0}
  end

  test "the count comes with the event, and again when it is read elsewhere", %{room: room} do
    {200, %{"next_batch" => since}} = Client.sync(@alice, %{})
    id = say(room, @bob_id, "hello")

    {200, body} = Client.sync(@alice, %{"since" => since})
    assert %{"timeline" => %{"events" => [%{"event_id" => ^id}]}} = body["rooms"]["join"][room]
    assert pair(body["rooms"]["join"][room]["unread_notifications"]) == {1, 0}

    # read on another device
    assert {200, _} = Ephemeral.read_markers(@alice, room, %{"m.read.private" => id})
    assert unread(@alice, room, %{"since" => body["next_batch"]}) == {0, 0}
  end

  test "sending is having read", %{room: room} do
    say(room, @bob_id, "one")
    say(room, @bob_id, "two")
    assert unread(@alice, room) == {2, 0}
    say(room, @alice_id, "yes")
    assert unread(@alice, room) == {0, 0}
    say(room, @bob_id, "three")
    assert unread(@alice, room) == {1, 0}
  end

  test "threads and the main timeline apart, if the filter asks", %{room: room} do
    root = say(room, @alice_id, "root")
    first = say(room, @bob_id, "in the thread", relates("m.thread", root))
    reply = say(room, @bob_id, "alice!", relates("m.thread", root))
    # it relates to a message of the thread, so it is in the thread
    say(room, @bob_id, "see that", relates("m.reference", reply))
    main = say(room, @bob_id, "in the room")
    # the root is in the main timeline, and so is what refers to it
    say(room, @bob_id, "see this", relates("m.reference", root))

    assert by_thread(@alice, room) == {{2, 0}, %{root => {3, 1}}}
    # all together, for a client that does not tell them apart
    assert unread(@alice, room) == {5, 1}
    refute Map.has_key?(sync(@alice, room), "unread_thread_notifications")

    assert {200, _} = Ephemeral.receipt(@alice, room, "m.read", first, %{"thread_id" => root})
    assert by_thread(@alice, room) == {{2, 0}, %{root => {2, 1}}}
    assert {200, _} = Ephemeral.receipt(@alice, room, "m.read", main, %{"thread_id" => "main"})
    assert by_thread(@alice, room) == {{1, 0}, %{root => {2, 1}}}

    # an answer in the thread reads the thread, not the room
    say(room, @alice_id, "yes", relates("m.thread", root))
    assert by_thread(@alice, room) == {{1, 0}, %{}}
  end

  test "a muted room does not count, and a rule speaks for what comes after it", %{room: room} do
    say(room, @bob_id, "before")

    assert {200, _} =
             AccountData.put_rule(@alice, "global", "room", room, %{"actions" => []}, %{})

    say(room, @bob_id, "after")
    say(room, @bob_id, "alice?")
    assert unread(@alice, room) == {2, 1}
  end

  test "a redacted message is not unread", %{room: room} do
    id = say(room, @bob_id, "alice, never mind")
    say(room, @bob_id, "hello")
    assert unread(@alice, room) == {2, 1}
    submit(room, @bob_id, "m.room.redaction", %{"redacts" => id}, %{"redacts" => id})
    assert unread(@alice, room) == {1, 0}
  end

  test "whoever left has nothing unread there when they come back", %{room: room} do
    say(room, @alice_id, "hello")
    assert unread(@bob, room) == {1, 0}
    member(room, @bob_id, "leave")
    say(room, @alice_id, "bob is gone")
    member(room, @bob_id, "join")
    assert unread(@bob, room) == {0, 0}
    say(room, @alice_id, "welcome back")
    assert unread(@bob, room) == {1, 0}
  end

  test "everyone is mentioned by who has the power to", %{room: room} do
    everyone = %{"m.mentions" => %{"room" => true}}
    say(room, @bob_id, "@room", everyone)
    assert unread(@carol, room) == {1, 0}
    say(room, @alice_id, "@room", everyone)
    assert unread(@carol, room) == {2, 1}

    # from room version 12 the creator is above any level, and written in none
    {:ok, twelve} = Room.create(@alice_id, version: "12", preset: "public_chat")
    member(twelve, @bob_id, "join")
    say(twelve, @alice_id, "@room", everyone)
    assert unread(@bob, twelve) == {1, 1}
  end

  test "no more are kept than are worth counting", %{room: room} do
    limits = Application.get_env(:sukhi_matrix, :limits)
    Application.put_env(:sukhi_matrix, :limits, notifications_per_room: 2)

    on_exit(fn ->
      if limits,
        do: Application.put_env(:sukhi_matrix, :limits, limits),
        else: Application.delete_env(:sukhi_matrix, :limits)
    end)

    say(room, @bob_id, "alice: one")
    say(room, @bob_id, "two")
    say(room, @bob_id, "three")
    assert unread(@alice, room) == {3, 1}
    assert :ok = Notifications.trim()
    assert unread(@alice, room) == {2, 0}
    assert unread(@bob, room) == {0, 0}
  end
end
