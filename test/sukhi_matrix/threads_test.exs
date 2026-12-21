# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.ThreadsTest do
  # What standard clients need of threads: relations bundled into events,
  # the relationship endpoints, the room's threads, and per-thread counts in /sync.
  use SukhiMatrix.DataCase, async: false

  import Plug.Test

  alias SukhiMatrix.Client.{Ephemeral, Relations}
  alias SukhiMatrix.Federation, as: Fed
  alias SukhiMatrix.Federation.Server
  alias SukhiMatrix.Room.Events
  alias SukhiMatrix.{Auth, FakeServer, Room, Store}

  @alice_id "@alice:sukhi.social"
  @bob_id "@bob:sukhi.social"
  @alice %Auth{user_id: @alice_id, device_id: "A", sub: "alice"}
  @bob %Auth{user_id: @bob_id, device_id: "B", sub: "bob"}
  @mallory "@mallory:remote.test"
  @version "11"

  setup do
    Fed.Transport.Loopback.reset()
    on_exit(&Fed.Transport.Loopback.reset/0)
    {:ok, room} = Room.create(@alice_id, version: @version, preset: "public_chat")
    join(room, @bob_id)
    %{room: room}
  end

  # ── helpers ─────────────────────────────────────────────────────────────

  defp send_event(room, sender, type, content, extra \\ %{}) do
    {:ok, id} =
      Room.submit(
        room,
        Map.merge(%{"type" => type, "sender" => sender, "content" => content}, extra)
      )

    id
  end

  defp text(room, sender, body, relates \\ nil) do
    content = %{"msgtype" => "m.text", "body" => body}
    content = if relates, do: Map.put(content, "m.relates_to", relates), else: content
    send_event(room, sender, "m.room.message", content)
  end

  defp reply(room, sender, root, body \\ "re"),
    do: text(room, sender, body, %{"rel_type" => "m.thread", "event_id" => root})

  defp edit(room, sender, original, body) do
    send_event(room, sender, "m.room.message", %{
      "msgtype" => "m.text",
      "body" => "* " <> body,
      "m.new_content" => %{"msgtype" => "m.text", "body" => body},
      "m.relates_to" => %{"rel_type" => "m.replace", "event_id" => original}
    })
  end

  defp react(room, sender, target, key) do
    send_event(room, sender, "m.reaction", %{
      "m.relates_to" => %{"rel_type" => "m.annotation", "event_id" => target, "key" => key}
    })
  end

  defp redact(room, id, sender) do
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

  defp messages(who, room, query \\ %{"dir" => "b", "limit" => "100"}) do
    {200, %{"chunk" => chunk}} = SukhiMatrix.Client.messages(who, room, query)
    Map.new(chunk, &{&1["event_id"], &1})
  end

  defp relations(event), do: get_in(event, ["unsigned", "m.relations"]) || %{}

  defp rel(who, room, id, type \\ nil, event_type \\ nil, query \\ %{}),
    do: Relations.relations(who, room, id, type, event_type, query)

  defp ids({200, %{"chunk" => chunk}}), do: Enum.map(chunk, & &1["event_id"])

  # ── bundled into events ─────────────────────────────────────────────────

  describe "m.thread bundled into the root" do
    test "count, the latest event and whether the reader took part", %{room: room} do
      root = text(room, @alice_id, "root")
      reply(room, @bob_id, root, "one")
      last = reply(room, @bob_id, root, "two")

      event = messages(@alice, room)[root]
      thread = relations(event)["m.thread"]
      assert thread["count"] == 2
      assert thread["current_user_participated"] == true
      assert thread["latest_event"]["event_id"] == last
      assert thread["latest_event"]["content"]["body"] == "two"
      assert thread["latest_event"]["room_id"] == room

      # bob replied: he took part; carol (not the root's sender, no reply) did not
      assert relations(messages(@bob, room)[root])["m.thread"]["current_user_participated"]
      join(room, "@carol:sukhi.social")
      carol = %Auth{user_id: "@carol:sukhi.social", device_id: "C", sub: "carol"}
      refute relations(messages(carol, room)[root])["m.thread"]["current_user_participated"]

      # events with nothing related have no m.relations
      refute Map.has_key?(messages(@alice, room)[last]["unsigned"] || %{}, "m.relations")
    end

    test "is in /sync's timeline too", %{room: room} do
      root = text(room, @alice_id, "root")
      reply(room, @bob_id, root)

      assert {200, %{"rooms" => %{"join" => %{^room => %{"timeline" => %{"events" => events}}}}}} =
               SukhiMatrix.Client.sync(@alice, %{})

      event = Enum.find(events, &(&1["event_id"] == root))
      assert relations(event)["m.thread"]["count"] == 1
    end

    test "a redacted reply leaves the thread; a redacted root keeps its thread", %{room: room} do
      root = text(room, @alice_id, "root")
      a = reply(room, @bob_id, root, "a")
      b = reply(room, @bob_id, root, "b")
      redact(room, b, @bob_id)

      thread = relations(messages(@alice, room)[root])["m.thread"]
      assert thread["count"] == 1
      assert thread["latest_event"]["event_id"] == a

      redact(room, root, @alice_id)
      event = messages(@alice, room)[root]
      assert relations(event)["m.thread"]["count"] == 1
      assert event["content"] == %{}
      assert {200, %{"chunk" => [%{"event_id" => ^root}]}} = Relations.threads(@alice, room, %{})

      redact(room, a, @bob_id)
      refute Map.has_key?(relations(messages(@alice, room)[root]), "m.thread")
      assert {200, %{"chunk" => []}} = Relations.threads(@alice, room, %{})
    end

    test "a reply the reader may not see is not counted", %{room: room} do
      {:ok, hidden} = Room.create(@alice_id, version: @version, preset: "public_chat")

      {:ok, _} =
        Room.submit(hidden, %{
          "type" => "m.room.history_visibility",
          "state_key" => "",
          "sender" => @alice_id,
          "content" => %{"history_visibility" => "joined"}
        })

      root = text(hidden, @alice_id, "root")
      reply(hidden, @alice_id, root, "before bob")
      join(hidden, @bob_id)
      reply(hidden, @alice_id, root, "after bob")

      assert relations(messages(@alice, hidden)[root])["m.thread"]["count"] == 2
      # the root is not his to see, nor the first reply
      assert messages(@bob, hidden)[root] == nil
      assert {404, _} = rel(@bob, hidden, root)
      _ = room
    end
  end

  describe "m.replace bundled into the original" do
    test "the newest valid edit, as a whole event, the content left alone", %{room: room} do
      original = text(room, @alice_id, "typo")
      edit(room, @alice_id, original, "first fix")
      newest = edit(room, @alice_id, original, "second fix")
      # not the sender's: ignored
      edit(room, @bob_id, original, "vandal")

      event = messages(@alice, room)[original]
      assert event["content"]["body"] == "typo"
      replace = relations(event)["m.replace"]
      assert replace["event_id"] == newest
      assert replace["content"]["m.new_content"]["body"] == "second fix"
      assert replace["sender"] == @alice_id
      assert is_integer(replace["origin_server_ts"])
    end

    test "an edit of an edit, one without m.new_content, and of a redacted original do not count",
         %{room: room} do
      original = text(room, @alice_id, "orig")
      first = edit(room, @alice_id, original, "fixed")
      edit(room, @alice_id, first, "edit of an edit")

      text(room, @alice_id, "no new content", %{"rel_type" => "m.replace", "event_id" => original})

      all = messages(@alice, room)
      assert relations(all[original])["m.replace"]["event_id"] == first
      refute Map.has_key?(relations(all[first]), "m.replace")

      redact(room, original, @alice_id)
      refute Map.has_key?(relations(messages(@alice, room)[original]), "m.replace")
    end

    test "a redacted edit goes back to the one before", %{room: room} do
      original = text(room, @alice_id, "orig")
      one = edit(room, @alice_id, original, "one")
      two = edit(room, @alice_id, original, "two")
      redact(room, two, @alice_id)
      assert relations(messages(@alice, room)[original])["m.replace"]["event_id"] == one
    end

    test "the latest event of a thread carries its edit", %{room: room} do
      root = text(room, @alice_id, "root")
      r = reply(room, @bob_id, root, "typo")
      fix = edit(room, @bob_id, r, "fixed")

      latest = relations(messages(@alice, room)[root])["m.thread"]["latest_event"]
      assert latest["event_id"] == r
      assert relations(latest)["m.replace"]["event_id"] == fix
    end
  end

  describe "m.reference and m.annotation" do
    test "references are bundled; reactions are not, and are read from /relations", %{room: room} do
      target = text(room, @alice_id, "target")

      ref =
        send_event(room, @bob_id, "m.room.message", %{
          "msgtype" => "m.text",
          "body" => "see",
          "m.relates_to" => %{"rel_type" => "m.reference", "event_id" => target}
        })

      heart = react(room, @bob_id, target, "❤")

      event = messages(@alice, room)[target]
      assert relations(event) == %{"m.reference" => %{"chunk" => [%{"event_id" => ref}]}}

      assert ids(rel(@alice, room, target, "m.annotation")) == [heart]
      assert ids(rel(@alice, room, target, "m.annotation", "m.reaction")) == [heart]
      assert ids(rel(@alice, room, target, "m.annotation", "m.room.message")) == []
    end
  end

  # ── /relations ──────────────────────────────────────────────────────────

  describe "GET /relations" do
    test "newest first by default, oldest first for dir=f, by type", %{room: room} do
      root = text(room, @alice_id, "root")
      a = reply(room, @bob_id, root, "a")
      b = reply(room, @alice_id, root, "b")
      e = edit(room, @alice_id, root, "root!")

      assert ids(rel(@alice, room, root)) == [e, b, a]
      assert ids(rel(@alice, room, root, nil, nil, %{"dir" => "f"})) == [a, b, e]
      assert ids(rel(@alice, room, root, "m.thread")) == [b, a]
      assert ids(rel(@alice, room, root, "m.replace")) == [e]
    end

    test "pages, with next_batch and prev_batch, and `to`", %{room: room} do
      root = text(room, @alice_id, "root")
      [a, b, c] = for n <- 1..3, do: reply(room, @bob_id, root, "r#{n}")

      assert {200, %{"chunk" => p1, "next_batch" => token} = body} =
               rel(@alice, room, root, "m.thread", nil, %{"limit" => "2"})

      assert Enum.map(p1, & &1["event_id"]) == [c, b]
      refute Map.has_key?(body, "prev_batch")

      assert {200, %{"chunk" => p2} = last} =
               rel(@alice, room, root, "m.thread", nil, %{"limit" => "2", "from" => token})

      assert Enum.map(p2, & &1["event_id"]) == [a]
      refute Map.has_key?(last, "next_batch")
      assert Map.has_key?(last, "prev_batch")

      stop = Store.event(a).id
      assert ids(rel(@alice, room, root, "m.thread", nil, %{"to" => stop})) == [c, b]
    end

    test "recurse reaches events related to the related", %{room: room} do
      root = text(room, @alice_id, "root")
      r = reply(room, @bob_id, root)
      heart = react(room, @alice_id, r, "👍")

      assert ids(rel(@alice, room, root)) == [r]

      assert {200, %{"chunk" => chunk, "recursion_depth" => 3}} =
               rel(@alice, room, root, nil, nil, %{"recurse" => "true"})

      assert Enum.map(chunk, & &1["event_id"]) == [heart, r]
      refute Map.has_key?(elem(rel(@alice, room, root), 1), "recursion_depth")
    end

    test "a parent that is not there is 404, a room one is not in 403, bad parameters 400", %{
      room: room
    } do
      assert {404, %{"errcode" => "M_NOT_FOUND"}} = rel(@alice, room, "$nope")
      assert {403, _} = rel(%Auth{@alice | user_id: "@zed:sukhi.social"}, room, "$nope")
      root = text(room, @alice_id, "root")
      assert {400, _} = rel(@alice, room, root, nil, nil, %{"dir" => "x"})
      assert {400, _} = rel(@alice, room, root, nil, nil, %{"limit" => "0"})
      assert {400, _} = rel(@alice, room, root, nil, nil, %{"from" => "d4"})
      assert {400, _} = rel(@alice, room, root, nil, nil, %{"recurse" => "maybe"})
    end

    test "is found by its path, with the event ID encoded" do
      reg = %{
        "id" => "t",
        "url" => "https://t.example",
        "as_token" => String.duplicate("a", 40),
        "hs_token" => String.duplicate("b", 40),
        "sender_localpart" => "tbot",
        "namespaces" => %{}
      }

      {:ok, parsed} = SukhiMatrix.AppService.Registration.parse(reg)
      SukhiMatrix.AppService.set([parsed])
      on_exit(&SukhiMatrix.AppService.reset/0)

      {:ok, room} = Room.create("@tbot:sukhi.social", version: @version)
      root = text(room, "@tbot:sukhi.social", "root")
      r = reply(room, "@tbot:sukhi.social", root)

      get = fn path ->
        conn(:get, path)
        |> Plug.Conn.put_req_header("authorization", "Bearer " <> reg["as_token"])
        |> SukhiMatrix.Web.call([])
      end

      base = "/_matrix/client/v1/rooms/#{URI.encode_www_form(room)}"
      conn = get.("#{base}/relations/#{URI.encode_www_form(root)}/m.thread")
      assert conn.status == 200, conn.resp_body
      assert [%{"event_id" => ^r}] = JSON.decode!(conn.resp_body)["chunk"]

      conn = get.("#{base}/threads?include=participated")
      assert conn.status == 200
      assert [%{"event_id" => ^root}] = JSON.decode!(conn.resp_body)["chunk"]
    end
  end

  # ── /threads ────────────────────────────────────────────────────────────

  describe "GET /threads" do
    test "the thread roots, the most recently written in first, with their threads", %{room: room} do
      one = text(room, @alice_id, "one")
      two = text(room, @alice_id, "two")
      reply(room, @bob_id, one)
      reply(room, @bob_id, two)
      reply(room, @bob_id, one)

      assert {200, %{"chunk" => chunk} = body} = Relations.threads(@alice, room, %{})
      refute Map.has_key?(body, "next_batch")
      assert Enum.map(chunk, & &1["event_id"]) == [one, two]
      assert relations(hd(chunk))["m.thread"]["count"] == 2
    end

    test "include=participated, and paging", %{room: room} do
      roots = for n <- 1..3, do: text(room, @alice_id, "t#{n}")
      stranger = text(room, @bob_id, "bob's")
      for r <- roots, do: reply(room, @bob_id, r)
      reply(room, @alice_id, stranger)
      other = text(room, @bob_id, "no alice here")
      reply(room, @bob_id, other)

      assert {200, %{"chunk" => all}} = Relations.threads(@alice, room, %{})
      assert length(all) == 5

      assert {200, %{"chunk" => mine}} =
               Relations.threads(@alice, room, %{"include" => "participated"})

      assert Enum.sort(Enum.map(mine, & &1["event_id"])) == Enum.sort([stranger | roots])

      assert {200, %{"chunk" => p1, "next_batch" => token}} =
               Relations.threads(@alice, room, %{"limit" => "2"})

      assert {200, %{"chunk" => p2, "next_batch" => token2}} =
               Relations.threads(@alice, room, %{"limit" => "2", "from" => token})

      assert {200, %{"chunk" => p3} = last} =
               Relations.threads(@alice, room, %{"limit" => "2", "from" => token2})

      assert length(p1 ++ p2 ++ p3) == 5
      assert Enum.uniq(Enum.map(p1 ++ p2 ++ p3, & &1["event_id"])) |> length() == 5
      refute Map.has_key?(last, "next_batch")

      assert {400, _} = Relations.threads(@alice, room, %{"include" => "some"})
      assert {400, _} = Relations.threads(@alice, room, %{"from" => "nope"})
      assert {403, _} = Relations.threads(%Auth{@alice | user_id: "@zed:sukhi.social"}, room, %{})
    end
  end

  # ── from another server ─────────────────────────────────────────────────

  describe "from another server" do
    test "a thread reply that arrives by federation is counted", %{room: room} do
      remote = FakeServer.start("remote.test")
      root = text(room, @alice_id, "root")
      join_pdu = remote_join(remote, room)

      pdu =
        remote_event(
          remote,
          room,
          %{
            "type" => "m.room.message",
            "content" => %{
              "msgtype" => "m.text",
              "body" => "from afar",
              "m.relates_to" => %{"rel_type" => "m.thread", "event_id" => root}
            }
          },
          join_pdu
        )

      send_pdus(remote, [pdu])

      thread = relations(messages(@alice, room)[root])["m.thread"]
      assert thread["count"] == 1
      assert thread["latest_event"]["sender"] == @mallory
      assert ids(rel(@alice, room, root, "m.thread")) == [pdu["event_id"]]
    end

    defp remote_join(remote, room) do
      seg = &Fed.Client.seg/1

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
    end
  end

  # ── /sync: unread_thread_notifications ──────────────────────────────────

  describe "unread_thread_notifications" do
    @filter %{"room" => %{"timeline" => %{"unread_thread_notifications" => true}}}

    defp counts(who, room, filter) do
      {200, body} = SukhiMatrix.Client.sync(who, %{"filter" => filter})
      body["rooms"]["join"][room]["unread_thread_notifications"]
    end

    test "per thread, others' messages after what was read of the thread", %{room: room} do
      one = text(room, @alice_id, "one")
      two = text(room, @alice_id, "two")
      a1 = reply(room, @bob_id, one)
      reply(room, @bob_id, one)
      b2 = reply(room, @bob_id, two)
      reply(room, @alice_id, two, "alice's own")

      filter = JSON.encode!(@filter)

      assert counts(@alice, room, filter) == %{
               one => %{"notification_count" => 2, "highlight_count" => 0},
               two => %{"notification_count" => 1, "highlight_count" => 0}
             }

      # without the flag, nothing
      assert counts(@alice, room, nil) == nil
      assert counts(@alice, room, JSON.encode!(%{"room" => %{}})) == nil

      # a receipt in a thread
      assert {200, _} =
               Ephemeral.receipt(@alice, room, "m.read", a1, %{"thread_id" => one})

      assert counts(@alice, room, filter)[one]["notification_count"] == 1

      # a private receipt counts too; an unthreaded one covers every thread
      assert {200, _} = Ephemeral.receipt(@alice, room, "m.read.private", b2, %{})
      assert counts(@alice, room, filter) == nil
    end

    test "a filter that was posted is used by its ID; the same one again has the same ID", %{
      room: room
    } do
      root = text(room, @alice_id, "root")
      reply(room, @bob_id, root)

      assert {200, %{"filter_id" => id}} =
               SukhiMatrix.Client.put_filter(@alice, @alice_id, @filter)

      assert {200, %{"filter_id" => ^id}} =
               SukhiMatrix.Client.put_filter(@alice, @alice_id, @filter)

      assert {200, @filter} = SukhiMatrix.Client.get_filter(@alice, @alice_id, id)
      assert {404, _} = SukhiMatrix.Client.get_filter(@alice, @alice_id, "999")
      assert {403, _} = SukhiMatrix.Client.get_filter(@alice, @bob_id, id)

      assert {413, _} =
               SukhiMatrix.Client.put_filter(@alice, @alice_id, %{
                 "x" => String.duplicate("a", 20_000)
               })

      assert %{^root => %{"notification_count" => 1}} = counts(@alice, room, id)
      # nor is it Bob's filter
      assert counts(@bob, room, id) == nil
    end

    test "a message of someone else after the read position makes the thread unread in an incremental sync",
         %{room: room} do
      root = text(room, @alice_id, "root")
      {200, %{"next_batch" => since}} = SukhiMatrix.Client.sync(@alice, %{})
      reply(room, @bob_id, root)

      {200, body} =
        SukhiMatrix.Client.sync(@alice, %{"since" => since, "filter" => JSON.encode!(@filter)})

      assert %{^root => %{"notification_count" => 1}} =
               body["rooms"]["join"][room]["unread_thread_notifications"]
    end
  end

  # ── receipts in threads and topics ──────────────────────────────────────

  describe "threaded receipts" do
    test "main and a thread are told apart, and a topic's unread follows its thread", %{
      room: room
    } do
      root =
        send_event(room, @alice_id, "m.room.message", %{
          "msgtype" => "m.text",
          "body" => "t",
          "org.sukhi.topic" => "topic"
        })

      a = reply(room, @alice_id, root, "a")
      b = reply(room, @alice_id, root, "b")

      assert {200, _} = Ephemeral.receipt(@bob, room, "m.read", a, %{"thread_id" => root})

      assert {200, %{"topics" => [%{"unread" => 1}]}} =
               SukhiMatrix.Client.Topics.list(@bob, room, %{})

      assert {200, _} = Ephemeral.receipt(@bob, room, "m.read", b, %{"thread_id" => "main"})

      assert {200, %{"topics" => [%{"unread" => 1}]}} =
               SukhiMatrix.Client.Topics.list(@bob, room, %{})

      assert {200, _} = Ephemeral.receipt(@bob, room, "m.read", b, %{})

      assert {200, %{"topics" => [%{"unread" => 0}]}} =
               SukhiMatrix.Client.Topics.list(@bob, room, %{})

      assert {400, _} = Ephemeral.receipt(@bob, room, "m.read", b, %{"thread_id" => "nonsense"})
    end
  end
end
