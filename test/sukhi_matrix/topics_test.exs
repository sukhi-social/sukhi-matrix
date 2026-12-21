# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.TopicsTest do
  # The topic index and its listing: kept up to date as events are written, by
  # us and by other servers, and the same as one made again from the events.
  use SukhiMatrix.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias SukhiMatrix.Client.Ephemeral
  alias SukhiMatrix.Client.Topics, as: Api
  alias SukhiMatrix.Federation.{Client, Server, Transport.Loopback}
  alias SukhiMatrix.Room.Events
  alias SukhiMatrix.{Auth, FakeServer, Repo, Room, Store}

  @alice_id "@alice:sukhi.social"
  @bob_id "@bob:sukhi.social"
  @alice %Auth{user_id: @alice_id, device_id: "A", sub: "alice"}
  @bob %Auth{user_id: @bob_id, device_id: "B", sub: "bob"}
  @mallory "@mallory:remote.test"
  @version "11"

  setup do
    Loopback.reset()
    on_exit(&Loopback.reset/0)
    {:ok, room_id} = Room.create(@alice_id, version: @version, preset: "public_chat")
    %{room: room_id}
  end

  # ── helpers ─────────────────────────────────────────────────────────────

  defp message(room, sender, content) do
    {:ok, id} =
      Room.submit(room, %{"type" => "m.room.message", "sender" => sender, "content" => content})

    id
  end

  defp start(room, title, sender \\ @alice_id, body \\ "first"),
    do:
      message(room, sender, %{"msgtype" => "m.text", "body" => body, "org.sukhi.topic" => title})

  defp follow(room, root, sender \\ @alice_id, body \\ "more") do
    message(room, sender, %{
      "msgtype" => "m.text",
      "body" => body,
      "m.relates_to" => %{"rel_type" => "m.thread", "event_id" => root, "is_falling_back" => true}
    })
  end

  defp retitle(room, root, title, sender \\ @alice_id) do
    message(room, sender, %{
      "msgtype" => "m.text",
      "body" => "* edited",
      "m.new_content" => %{"msgtype" => "m.text", "body" => "first", "org.sukhi.topic" => title},
      "m.relates_to" => %{"rel_type" => "m.replace", "event_id" => root}
    })
  end

  defp redact(room, id, sender \\ @alice_id) do
    {:ok, _} =
      Room.submit(room, %{
        "type" => "m.room.redaction",
        "sender" => sender,
        "redacts" => id,
        "content" => %{"redacts" => id}
      })
  end

  defp join(room, user) do
    {:ok, _} =
      Room.submit(room, %{
        "type" => "m.room.member",
        "state_key" => user,
        "sender" => user,
        "content" => %{"membership" => "join"}
      })
  end

  defp state(room, type, key, sender, content) do
    {:ok, _} =
      Room.submit(room, %{
        "type" => type,
        "state_key" => key,
        "sender" => sender,
        "content" => content
      })
  end

  defp rows(room), do: SukhiMatrix.Topics.rows(room, nil, 1000)

  defp list(who, room, query \\ %{}), do: Api.list(who, room, query)

  defp titles({200, %{"topics" => topics}}), do: Enum.map(topics, & &1["topic"])

  # ── the index ───────────────────────────────────────────────────────────

  describe "the index" do
    test "a first message and what follows it", %{room: room} do
      root = start(room, "federation PR")
      a = follow(room, root)
      b = follow(room, root, @alice_id, "again")
      message(room, @alice_id, %{"msgtype" => "m.text", "body" => "general talk"})

      assert [row] = rows(room)
      assert row.root_event_id == root
      assert row.topic == "federation PR"
      assert row.topic_key == "federation pr"
      assert row.message_count == 3
      assert row.last_event_id == b
      assert row.last_sender == @alice_id
      assert row.last_stream == Store.event(b).id
      refute row.redacted
      assert a != b
    end

    test "a message that follows no topic is no topic, and a blank or long title is none", %{
      room: room
    } do
      follow(room, "$nothing")
      start(room, "   ")
      start(room, String.duplicate("x", 256))
      assert rows(room) == []
    end

    test "the title is normalised in one place", %{room: room} do
      assert SukhiMatrix.Topics.key("  Ｆederation　PR  ") == "federation pr"
      assert SukhiMatrix.Topics.key("ＡＢＣ") == "abc"
      start(room, "Release")
      start(room, " release ")
      assert [_, _] = SukhiMatrix.Topics.by_title(room, "RELEASE")
    end

    test "a title is changed by its first message's sender, and by no one else", %{room: room} do
      join(room, @bob_id)
      root = start(room, "old")
      retitle(room, root, "stolen", @bob_id)
      assert [%{topic: "old"}] = rows(room)

      retitle(room, root, "new")
      assert [%{topic: "new", topic_key: "new", message_count: 1}] = rows(room)
      # the edit is not a message of the topic
      assert [%{last_event_id: ^root}] = rows(room)
    end

    test "a first message that is redacted is no longer listed; what followed stays", %{
      room: room
    } do
      root = start(room, "gone")
      follow(room, root)
      redact(room, root)

      assert [] = rows(room)
      assert %{redacted: true} = Repo.get_by(SukhiMatrix.Topics.Row, root_event_id: root)
      assert titles(list(@alice, room)) == []
      assert {404, _} = Api.get(@alice, room, root)
      # a message after that follows nothing
      follow(room, root)
      assert Repo.get_by(SukhiMatrix.Topics.Row, root_event_id: root).message_count == 2
    end

    test "a message that is redacted leaves the topic's count and last message", %{room: room} do
      root = start(room, "t")
      a = follow(room, root)
      b = follow(room, root)
      redact(room, b)
      assert [%{message_count: 2, last_event_id: ^a}] = rows(room)

      redact(room, a)
      assert [%{message_count: 1, last_event_id: ^root}] = rows(room)
    end

    test "a title edit that is redacted goes back to the one before", %{room: room} do
      root = start(room, "one")
      first = retitle(room, root, "two")
      second = retitle(room, root, "three")
      assert [%{topic: "three"}] = rows(room)
      redact(room, second)
      assert [%{topic: "two"}] = rows(room)
      redact(room, first)
      assert [%{topic: "one"}] = rows(room)
    end

    test "two topics may have the same title", %{room: room} do
      a = start(room, "same")
      b = start(room, "Same")
      assert [_, _] = rows(room)

      assert Enum.sort(Enum.map(SukhiMatrix.Topics.by_title(room, "same"), & &1.root_event_id)) ==
               Enum.sort([a, b])
    end

    test "an index that breaks does not fail the event, /messages or /sync", %{room: room} do
      Repo.query!("ALTER TABLE matrix_topics RENAME TO matrix_topics_gone")

      log =
        capture_log(fn ->
          root = start(room, "still written")
          assert Store.event(root)
          follow(room, root)
        end)

      assert log =~ "topic index not updated in #{room}"
      refute log =~ "still written"

      assert {200, %{"chunk" => chunk}} =
               SukhiMatrix.Client.messages(@alice, room, %{"dir" => "b"})

      assert Enum.any?(chunk, &(&1["content"]["org.sukhi.topic"] == "still written"))
      assert {200, _} = SukhiMatrix.Client.sync(@alice, %{})
    end
  end

  # ── another server's messages ───────────────────────────────────────────

  describe "from another server" do
    test "a first message and a follow-up that arrive by federation", %{room: room} do
      remote = FakeServer.start("remote.test")
      join_pdu = remote_join(remote, room)
      root = remote_event(remote, room, topic_content("from afar"), join_pdu)

      reply =
        remote_event(
          remote,
          room,
          %{
            "type" => "m.room.message",
            "content" => %{
              "msgtype" => "m.text",
              "body" => "yes",
              "m.relates_to" => %{"rel_type" => "m.thread", "event_id" => root["event_id"]}
            }
          },
          root
        )

      assert %{} = send_pdus(remote, [root, reply])

      assert [row] = rows(room)
      assert row.topic == "from afar"
      assert row.message_count == 2
      assert row.last_sender == @mallory
      assert row.last_event_id == reply["event_id"]

      assert {200, %{"topics" => [%{"topic" => "from afar", "senders" => 1}]}} =
               list(@alice, room)
    end

    defp topic_content(title),
      do: %{
        "type" => "m.room.message",
        "content" => %{"msgtype" => "m.text", "body" => "hi", "org.sukhi.topic" => title}
      }

    defp remote_join(remote, room) do
      seg = &Client.seg/1

      conn =
        FakeServer.call(
          remote,
          "GET",
          "/_matrix/federation/v1/make_join/#{seg.(room)}/#{seg.(@mallory)}?ver=11"
        )

      %{"event" => template} = FakeServer.json(conn)

      pdu =
        FakeServer.event(
          remote,
          @version,
          Map.put(template, "origin_server_ts", System.system_time(:millisecond))
        )

      conn =
        FakeServer.call(
          remote,
          "PUT",
          "/_matrix/federation/v2/send_join/#{seg.(room)}/#{seg.(pdu["event_id"])}",
          Server.wire(pdu)
        )

      assert conn.status == 200, conn.resp_body
      pdu
    end

    defp remote_event(remote, room, fields, prev) do
      fields =
        Map.merge(
          %{
            "room_id" => room,
            "sender" => @mallory,
            "origin_server_ts" => System.system_time(:millisecond),
            "depth" => prev["depth"] + 1,
            "prev_events" => [prev["event_id"]]
          },
          fields
        )

      fields =
        Map.put(fields, "auth_events", Events.auth_events(@version, fields, Store.state(room)))

      FakeServer.event(remote, @version, fields)
    end

    defp send_pdus(remote, pdus) do
      body = %{
        "origin" => remote.name,
        "origin_server_ts" => 1,
        "pdus" => Enum.map(pdus, &Server.wire/1),
        "edus" => []
      }

      conn =
        FakeServer.call(
          remote,
          "PUT",
          "/_matrix/federation/v1/send/t#{System.unique_integer([:positive])}",
          body
        )

      assert conn.status == 200, conn.resp_body
      FakeServer.json(conn)["pdus"]
    end
  end

  # ── the listing ─────────────────────────────────────────────────────────

  describe "the listing" do
    test "gives the topics newest message first, with their counts and senders", %{room: room} do
      join(room, @bob_id)
      a = start(room, "a")
      b = start(room, "b")
      follow(room, a, @bob_id)
      follow(room, a, @alice_id)

      assert {200, %{"topics" => [first, second]} = body} = list(@bob, room)
      refute Map.has_key?(body, "next_batch")
      assert first["topic"] == "a"
      assert first["message_count"] == 3
      assert first["senders"] == 2
      assert first["root_event_id"] == a
      assert is_integer(first["last_ts"])
      assert first["last_sender"] == @alice_id
      assert second["root_event_id"] == b

      assert {200, one} = Api.get(@bob, room, a)
      assert one == first
    end

    test "pages by the stream position", %{room: room} do
      roots = for n <- 1..5, do: start(room, "t#{n}")

      assert {200, %{"topics" => p1, "next_batch" => token}} =
               list(@alice, room, %{"limit" => "2"})

      assert Enum.map(p1, & &1["topic"]) == ["t5", "t4"]

      assert {200, %{"topics" => p2, "next_batch" => token2}} =
               list(@alice, room, %{"limit" => "2", "from" => token})

      assert Enum.map(p2, & &1["topic"]) == ["t3", "t2"]

      assert {200, %{"topics" => p3} = last} =
               list(@alice, room, %{"limit" => "2", "from" => token2})

      assert Enum.map(p3, & &1["topic"]) == ["t1"]
      refute Map.has_key?(last, "next_batch")

      # a topic that is written in moves to the front
      follow(room, hd(roots))
      assert hd(titles(list(@alice, room))) == "t1"

      assert {400, _} = list(@alice, room, %{"from" => "nonsense"})
      assert {400, _} = list(@alice, room, %{"limit" => "0"})
    end

    test "unread is what came after the room's read receipt", %{room: room} do
      join(room, @bob_id)
      root = start(room, "t")
      a = follow(room, root)
      follow(room, root)
      other = start(room, "other")

      assert {200, %{"topics" => topics}} = list(@bob, room)
      assert Map.new(topics, &{&1["topic"], &1["unread"]}) == %{"t" => 3, "other" => 1}

      assert {200, _} = Ephemeral.receipt(@bob, room, "m.read", a, %{})
      assert {200, %{"topics" => topics}} = list(@bob, room)
      assert Map.new(topics, &{&1["topic"], &1["unread"]}) == %{"t" => 1, "other" => 1}

      assert {200, _} = Ephemeral.receipt(@bob, room, "m.read", other, %{})
      assert {200, %{"topics" => topics}} = list(@bob, room)
      assert Enum.all?(topics, &(&1["unread"] == 0))
    end

    test "unread does not count the reader's own messages", %{room: room} do
      join(room, @bob_id)
      mine = start(room, "mine", @bob_id)
      follow(room, mine, @bob_id)
      mixed = start(room, "mixed", @bob_id)
      follow(room, mixed, @alice_id)
      before = follow(room, mixed, @alice_id)
      follow(room, mixed, @bob_id)
      last = follow(room, mixed, @alice_id)

      unread = fn who ->
        {200, %{"topics" => topics}} = list(who, room)
        Map.new(topics, &{&1["topic"], &1["unread"]})
      end

      # no receipt: the others' messages only
      assert unread.(@bob) == %{"mine" => 0, "mixed" => 3}
      assert unread.(@alice) == %{"mine" => 2, "mixed" => 2}
      assert {200, %{"unread" => 3}} = Api.get(@bob, room, mixed)

      # a receipt in the middle: the others' messages after it
      assert {200, _} = Ephemeral.receipt(@bob, room, "m.read", before, %{})
      assert unread.(@bob) == %{"mine" => 0, "mixed" => 1}

      assert {200, _} = Ephemeral.receipt(@bob, room, "m.read", last, %{})
      assert unread.(@bob) == %{"mine" => 0, "mixed" => 0}
    end

    test "a private receipt counts for unread, the later of the two, and is shown to no one else",
         %{room: room} do
      join(room, @bob_id)
      root = start(room, "t")
      a = follow(room, root)
      b = follow(room, root)
      c = follow(room, root)

      unread = fn ->
        {200, %{"topics" => [t]}} = list(@bob, room)
        t["unread"]
      end

      assert unread.() == 4
      assert {200, _} = Ephemeral.receipt(@bob, room, "m.read.private", b, %{})
      assert unread.() == 1
      # the later of the two
      assert {200, _} = Ephemeral.receipt(@bob, room, "m.read", a, %{})
      assert unread.() == 1
      assert {200, _} = Ephemeral.receipt(@bob, room, "m.read", c, %{})
      assert unread.() == 0

      # it is not in what others are given: not by /sync, not to other servers
      assert {200, _} = Ephemeral.receipt(@alice, room, "m.read.private", c, %{})
      assert {200, _} = Ephemeral.receipt(@bob, room, "m.read.private", c, %{})

      shown = fn who ->
        {200, %{"rooms" => %{"join" => %{^room => %{"ephemeral" => %{"events" => events}}}}}} =
          SukhiMatrix.Client.sync(who, %{})

        for %{"type" => "m.receipt", "content" => content} <- events,
            {_event, types} <- content,
            {type, users} <- types,
            {user, _} <- users,
            do: {type, user}
      end

      assert {"m.read", @bob_id} in shown.(@bob)
      assert {"m.read.private", @alice_id} in shown.(@alice)
      refute Enum.any?(shown.(@alice), &match?({"m.read.private", @bob_id}, &1))
      refute Enum.any?(shown.(@bob), &match?({"m.read.private", @alice_id}, &1))

      for row <- SukhiMatrix.Federation.Outbox.pending("remote.test"),
          do: refute(inspect(row) =~ "private")
    end

    test "only what the reader may see of a topic is shown", %{room: room} do
      state(room, "m.room.history_visibility", "", @alice_id, %{"history_visibility" => "joined"})
      hidden = start(room, "before bob")
      mixed = start(room, "across")
      follow(room, mixed)
      join(room, @bob_id)
      follow(room, mixed, @alice_id, "after")
      start(room, "after bob")

      assert {200, %{"topics" => topics}} = list(@bob, room)
      assert Enum.map(topics, & &1["topic"]) == ["after bob", "across"]
      across = Enum.find(topics, &(&1["topic"] == "across"))
      assert across["message_count"] == 1
      assert across["unread"] == 1
      assert {404, _} = Api.get(@bob, room, hidden)

      # alice was there for all of it
      assert {200, %{"topics" => all}} = list(@alice, room)
      assert length(all) == 3
      assert Enum.find(all, &(&1["topic"] == "across"))["message_count"] == 3
    end

    test "a room one is not in is 403; an encrypted room is 400", %{room: room} do
      start(room, "t")
      assert {403, %{"errcode" => "M_FORBIDDEN"}} = list(@bob, room)
      assert {403, _} = Api.get(@bob, room, "$x")
      assert {404, %{"errcode" => "M_NOT_FOUND"}} = list(@alice, "!nope:sukhi.social")

      state(room, "m.room.encryption", "", @alice_id, %{"algorithm" => "m.megolm.v1.aes-sha2"})
      assert {400, %{"errcode" => "M_INVALID_PARAM"}} = list(@alice, room)
      assert {400, _} = Api.get(@alice, room, "$x")
    end

    test "is on the unstable path, behind the user's sign-in" do
      conn =
        Plug.Test.conn(
          :get,
          "/_matrix/client/unstable/org.sukhi.topics/rooms/%21r%3Asukhi.social/topics"
        )
        |> SukhiMatrix.Web.call([])

      assert conn.status == 401
    end
  end

  # ── making it again ─────────────────────────────────────────────────────

  describe "rebuild" do
    test "is the same as what the writes made", %{room: room} do
      {:ok, other} = Room.create(@alice_id, version: @version, preset: "public_chat")
      join(room, @bob_id)

      a = start(room, "alpha")
      b = start(room, "Beta")
      c = follow(room, a, @bob_id)
      follow(room, a)
      retitle(room, b, "Gamma")
      d = follow(room, b)
      redact(room, d)
      gone = start(room, "gone")
      follow(room, gone)
      redact(room, gone)
      start(other, "elsewhere")
      redact(room, c)
      start(room, "alpha", @bob_id)

      snapshot = fn ->
        Repo.all(
          from r in SukhiMatrix.Topics.Row,
            where: not r.redacted,
            order_by: [r.room_id, r.root_event_id]
        )
        |> Enum.map(&Map.from_struct/1)
        |> Enum.map(&Map.delete(&1, :__meta__))
      end

      before = snapshot.()
      assert length(before) == 4

      assert SukhiMatrix.Topics.rebuild(nil) == 4
      assert snapshot.() == before

      assert SukhiMatrix.Topics.rebuild(room) == 3
      assert snapshot.() == before

      Mix.Task.rerun("sukhi_matrix.topics.rebuild", [])
      assert snapshot.() == before
    end
  end
end
