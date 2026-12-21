# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Federation.MembershipTest do
  # Our users join, leave and invite across servers; the other server is a
  # FakeServer that holds a room and answers as a resident server does.
  use SukhiMatrix.DataCase, async: false
  use Oban.Testing, repo: SukhiMatrix.Repo

  alias SukhiMatrix.{Auth, Client, FakeServer, Pdu, Room, Store}
  alias SukhiMatrix.Federation.{Server, Transport.Loopback}

  @bob %Auth{user_id: "@bob:sukhi.social", device_id: "BOBPHONE", sub: "bob"}
  @alice %Auth{user_id: "@alice:sukhi.social", device_id: "ALICEPHONE", sub: "alice"}
  @carol "@carol:remote.test"
  @room "!room:remote.test"
  @version "11"

  setup do
    Loopback.reset()
    on_exit(&Loopback.reset/0)
    {:ok, remote: FakeServer.start("remote.test")}
  end

  # A room of the remote's: create, carol, power levels, public join rules.
  defp remote_room(remote) do
    ev = fn fields, prev, auth ->
      base = %{
        "room_id" => @room,
        "sender" => @carol,
        "origin_server_ts" => System.system_time(:millisecond),
        "depth" => length(prev) + 1,
        "prev_events" => Enum.map(prev, & &1["event_id"]),
        "auth_events" => Enum.map(auth, & &1["event_id"])
      }

      FakeServer.event(remote, @version, Map.merge(base, fields))
    end

    create =
      ev.(
        %{
          "type" => "m.room.create",
          "state_key" => "",
          "content" => %{"room_version" => @version}
        },
        [],
        []
      )

    carol =
      ev.(
        %{
          "type" => "m.room.member",
          "state_key" => @carol,
          "content" => %{"membership" => "join"}
        },
        [create],
        [create]
      )

    pl =
      ev.(
        %{
          "type" => "m.room.power_levels",
          "state_key" => "",
          "content" => %{"users" => %{@carol => 100}}
        },
        [create, carol],
        [create, carol]
      )

    jr =
      ev.(
        %{
          "type" => "m.room.join_rules",
          "state_key" => "",
          "content" => %{"join_rule" => "public"}
        },
        [create, carol, pl],
        [create, pl, carol]
      )

    %{create: create, carol: carol, pl: pl, jr: jr, state: [create, carol, pl, jr]}
  end

  # What the remote answers: make_join with a template, send_join with its state.
  defp serve(remote, room, opts \\ []) do
    test = self()

    FakeServer.set_handler(remote, fn
      %{uri: "/_matrix/federation/v1/make_join/" <> _} ->
        {200,
         %{
           "room_version" => @version,
           "event" => %{
             "type" => "m.room.member",
             "sender" => "@bob:sukhi.social",
             "state_key" => "@bob:sukhi.social",
             "room_id" => @room,
             "content" => %{"membership" => "join"},
             "depth" => 5,
             "prev_events" => [room.jr["event_id"]],
             "auth_events" => [room.create["event_id"], room.pl["event_id"], room.jr["event_id"]]
           }
         }}

      %{uri: "/_matrix/federation/v2/send_join/" <> _, body: join} ->
        send(test, {:joined, join})
        state = Keyword.get(opts, :state, room.state)

        {200,
         %{
           "state" => Enum.map(state, &Server.wire/1),
           "auth_chain" => [],
           "members_omitted" => false
         }}

      %{uri: "/_matrix/federation/v1/query/directory?room_alias=" <> _} ->
        {200, %{"room_id" => @room, "servers" => ["remote.test"]}}
    end)
  end

  describe "joining a room of another server" do
    test "keeps its state as outliers and the join as the room's first event", %{remote: remote} do
      room = remote_room(remote)
      serve(remote, room)

      assert {200, %{"room_id" => @room}} = Client.join(@bob, @room)
      assert_received {:joined, join}
      assert join["sender"] == "@bob:sukhi.social"
      assert Map.keys(join["signatures"]) == ["sukhi.social"]

      assert Store.room(@room).creator == @carol
      assert Store.joined_users(@room) |> Enum.sort() == Enum.sort([@carol, "@bob:sukhi.social"])

      assert [%{pdu: %{"type" => "m.room.member", "sender" => "@bob:sukhi.social"}}] =
               Store.extremities(@room)

      assert Store.event(room.create["event_id"]).kind == "outlier"
      assert Store.joined_rooms("@bob:sukhi.social") == [@room]

      # it shows in /sync, with the state it was given
      {200, sync} = Client.sync(@bob, %{})
      assert %{@room => %{"state" => %{"events" => state}}} = sync["rooms"]["join"]
      assert "m.room.join_rules" in Enum.map(state, & &1["type"])
      assert {200, %{"joined" => joined}} = Client.joined_members(@bob, @room)
      assert Map.keys(joined) |> Enum.sort() == Enum.sort([@carol, "@bob:sukhi.social"])
    end

    test "and writes in it, the event going to the server", %{remote: remote} do
      serve(remote, remote_room(remote))
      assert {200, _} = Client.join(@bob, @room)

      assert {200, %{"event_id" => id}} =
               Client.send_event(@bob, @room, "m.room.message", "t1", %{
                 "msgtype" => "m.text",
                 "body" => "hi"
               })

      assert [%{event_id: ^id}] = SukhiMatrix.Federation.Outbox.pending("remote.test")

      assert_enqueued(
        worker: SukhiMatrix.Federation.Sender,
        args: %{"dest" => "remote.test", "origin" => "sukhi.social"}
      )
    end

    test "by alias of the other server", %{remote: remote} do
      serve(remote, remote_room(remote))
      assert {200, %{"room_id" => @room}} = Client.join(@bob, "#lounge:remote.test")

      assert_received {:fed_request, _,
                       %{
                         uri:
                           "/_matrix/federation/v1/query/directory?room_alias=%23lounge%3Aremote.test"
                       }}
    end

    test "a server that says no is told to the user and nothing is kept", %{remote: remote} do
      FakeServer.set_handler(remote, fn _ ->
        {403, %{"errcode" => "M_FORBIDDEN", "error" => "no"}}
      end)

      assert {403, %{"errcode" => "M_FORBIDDEN"}} = Client.join(@bob, @room)
      assert Store.room(@room) == nil
    end

    test "a room nobody answers for is not found", %{remote: _} do
      assert {502, _} = Client.join(@bob, "!none:unreachable.test")
    end

    test "a state that is not signed by the servers it names is refused", %{remote: remote} do
      room = remote_room(remote)
      stranger = FakeServer.start("stranger.test")
      Loopback.register("remote.test", fn _ -> {200, FakeServer.key_document(remote)} end)

      forged =
        Map.put(
          room.jr,
          "signatures",
          FakeServer.event(stranger, @version, %{
            "type" => "x",
            "sender" => "@a:stranger.test",
            "content" => %{},
            "room_id" => @room,
            "depth" => 1,
            "prev_events" => [],
            "auth_events" => [],
            "origin_server_ts" => 1
          })["signatures"]
        )

      serve(remote, room, state: [room.create, room.carol, room.pl, forged])
      # the handler registered by `serve` is the fake's own again
      Loopback.register("remote.test", fn
        %{uri: "/_matrix/key/v2/server"} -> {200, FakeServer.key_document(remote)}
        request -> Agent.get(remote.pid, & &1.handler).(request)
      end)

      assert {502, _} = Client.join(@bob, @room)
      assert Store.room(@room) == nil
    end

    test "a state without the create event, or with an event its auth events do not allow, is refused",
         %{remote: remote} do
      room = remote_room(remote)
      serve(remote, room, state: [room.carol, room.pl, room.jr])
      assert {502, _} = Client.join(@bob, @room)

      # carol's power levels, made by someone who is not in the room
      mallory =
        FakeServer.event(remote, @version, %{
          "type" => "m.room.power_levels",
          "state_key" => "",
          "sender" => "@mallory:remote.test",
          "room_id" => @room,
          "content" => %{},
          "depth" => 3,
          "origin_server_ts" => 1,
          "prev_events" => [room.carol["event_id"]],
          "auth_events" => [room.create["event_id"]]
        })

      serve(remote, room, state: [room.create, room.carol, mallory, room.jr])
      assert {502, _} = Client.join(@bob, @room)
      assert Store.room(@room) == nil
    end
  end

  describe "inviting someone of another server" do
    setup do
      {:ok, room_id} =
        Room.create("@alice:sukhi.social", version: @version, preset: "private_chat")

      {:ok, room_id: room_id}
    end

    test "is kept once that server has signed it", %{remote: remote, room_id: room_id} do
      FakeServer.set_handler(remote, fn %{
                                          uri: "/_matrix/federation/v2/invite/" <> _,
                                          body: %{
                                            "event" => event,
                                            "room_version" => @version,
                                            "invite_room_state" => stripped
                                          }
                                        } ->
        assert event["content"] == %{"membership" => "invite"}
        assert "m.room.join_rules" in Enum.map(stripped, & &1["type"])
        {:ok, signed} = Pdu.countersign(@version, event, "remote.test", remote.key)
        {200, %{"event" => signed}}
      end)

      assert {200, %{}} = Client.invite(@alice, room_id, %{"user_id" => "@dave:remote.test"})

      member = Store.state(room_id)[{"m.room.member", "@dave:remote.test"}]
      assert member["content"]["membership"] == "invite"
      assert Enum.sort(Map.keys(member["signatures"])) == ["remote.test", "sukhi.social"]
      # the other server has the invite already; nobody else to tell
      refute_enqueued(worker: SukhiMatrix.Federation.Sender)
    end

    test "is not kept when that server refuses", %{remote: remote, room_id: room_id} do
      FakeServer.set_handler(remote, fn _ ->
        {403, %{"errcode" => "M_FORBIDDEN", "error" => "no"}}
      end)

      assert {403, %{"errcode" => "M_FORBIDDEN"}} =
               Client.invite(@alice, room_id, %{"user_id" => "@dave:remote.test"})

      refute Map.has_key?(Store.state(room_id), {"m.room.member", "@dave:remote.test"})
    end

    test "is not kept when it comes back changed", %{remote: remote, room_id: room_id} do
      FakeServer.set_handler(remote, fn %{body: %{"event" => event}} ->
        other =
          FakeServer.event(
            remote,
            @version,
            Map.drop(Map.put(event, "origin_server_ts", 1), ["signatures", "hashes"])
          )

        {200, %{"event" => Server.wire(other)}}
      end)

      assert {502, _} = Client.invite(@alice, room_id, %{"user_id" => "@dave:remote.test"})
      refute Map.has_key?(Store.state(room_id), {"m.room.member", "@dave:remote.test"})
    end
  end

  describe "an invite from another server" do
    setup do
      Req.Test.stub(SukhiMatrix.Auth, fn
        %{request_path: "/oauth/resource/users/bob"} = conn ->
          Req.Test.json(conn, %{"username" => "bob"})

        conn ->
          Plug.Conn.send_resp(conn, 404, "")
      end)

      :ok
    end

    test "is shown in /sync with what the inviter sent, and turned down with leave", %{
      remote: remote
    } do
      pdu =
        FakeServer.event(remote, @version, %{
          "type" => "m.room.member",
          "sender" => @carol,
          "state_key" => "@bob:sukhi.social",
          "content" => %{"membership" => "invite"},
          "room_id" => @room,
          "origin_server_ts" => System.system_time(:millisecond),
          "depth" => 3,
          "prev_events" => ["$p"],
          "auth_events" => ["$a"]
        })

      stripped = [
        %{
          "type" => "m.room.name",
          "state_key" => "",
          "sender" => @carol,
          "content" => %{"name" => "Lounge"}
        }
      ]

      path =
        "/_matrix/federation/v2/invite/#{SukhiMatrix.Federation.Client.seg(@room)}/#{SukhiMatrix.Federation.Client.seg(pdu["event_id"])}"

      conn =
        FakeServer.call(remote, "PUT", path, %{
          "room_version" => @version,
          "event" => Server.wire(pdu),
          "invite_room_state" => stripped
        })

      assert conn.status == 200

      {200, sync} = Client.sync(@bob, %{})
      assert %{@room => %{"invite_state" => %{"events" => events}}} = sync["rooms"]["invite"]
      assert "Lounge" in for(%{"content" => %{"name" => n}} <- events, do: n)

      assert Enum.any?(
               events,
               &(&1["type"] == "m.room.member" and &1["content"]["membership"] == "invite")
             )

      FakeServer.set_handler(remote, fn
        %{uri: "/_matrix/federation/v1/make_leave/" <> _} ->
          {200,
           %{
             "room_version" => @version,
             "event" => %{
               "type" => "m.room.member",
               "sender" => "@bob:sukhi.social",
               "state_key" => "@bob:sukhi.social",
               "room_id" => @room,
               "content" => %{"membership" => "leave"},
               "depth" => 4,
               "prev_events" => [pdu["event_id"]],
               "auth_events" => ["$a"]
             }
           }}

        %{uri: "/_matrix/federation/v2/send_leave/" <> _} ->
          {200, %{}}
      end)

      assert {200, %{}} = Client.leave(@bob, @room)

      assert Store.state(@room)[{"m.room.member", "@bob:sukhi.social"}]["content"]["membership"] ==
               "leave"
    end
  end

  describe "names of another server" do
    test "an alias is asked of its server, and so is a profile", %{remote: remote} do
      FakeServer.set_handler(remote, fn
        %{uri: "/_matrix/federation/v1/query/directory?room_alias=" <> _} ->
          {200, %{"room_id" => @room, "servers" => ["remote.test", "other.test"]}}

        %{uri: "/_matrix/federation/v1/query/profile?user_id=%40carol%3Aremote.test"} ->
          {200, %{"displayname" => "Carol", "avatar_url" => "mxc://remote.test/x", "extra" => 1}}

        %{uri: "/_matrix/federation/v1/query/profile?" <> _} ->
          {404, %{"errcode" => "M_NOT_FOUND"}}
      end)

      assert {200, %{"room_id" => @room, "servers" => ["remote.test", "other.test"]}} =
               SukhiMatrix.Client.Directory.resolve(@bob, "#lounge:remote.test")

      assert {200, %{"displayname" => "Carol", "avatar_url" => "mxc://remote.test/x"} = profile} =
               SukhiMatrix.Client.Profile.get(@bob, @carol)

      refute Map.has_key?(profile, "extra")
      assert {404, _} = SukhiMatrix.Client.Profile.get(@bob, "@nobody:remote.test")
      assert {502, _} = SukhiMatrix.Client.Directory.resolve(@bob, "#x:unreachable.test")
    end
  end

  describe "history of a room of another server" do
    setup %{remote: remote} do
      room = remote_room(remote)
      serve(remote, room)
      assert {200, _} = Client.join(@bob, @room)
      join = hd(Store.extremities(@room)).pdu

      old =
        FakeServer.event(remote, @version, %{
          "type" => "m.room.message",
          "sender" => @carol,
          "room_id" => @room,
          "content" => %{"msgtype" => "m.text", "body" => "long ago"},
          "origin_server_ts" => 1,
          "depth" => 4,
          "prev_events" => [room.jr["event_id"]],
          "auth_events" => [room.create["event_id"], room.pl["event_id"], room.carol["event_id"]]
        })

      {:ok, room: room, join: join, old: old}
    end

    test "/messages goes on below the stream, asking other servers, and the token says where", %{
      remote: remote,
      join: join,
      old: old
    } do
      FakeServer.set_handler(remote, fn %{uri: "/_matrix/federation/v1/backfill/" <> _ = uri} ->
        assert uri =~ "v=#{URI.encode_www_form(join["event_id"])}"
        {200, %{"origin" => "remote.test", "pdus" => [Server.wire(old)]}}
      end)

      # the stream ends at our join, which is not the room's first event
      assert {200, %{"chunk" => [_], "end" => "d5"}} = Client.messages(@bob, @room, %{})

      assert {200, %{"chunk" => [event], "start" => "d5", "end" => "d4"}} =
               Client.messages(@bob, @room, %{"from" => "d5"})

      assert event["event_id"] == old["event_id"]
      assert event["content"]["body"] == "long ago"
      assert Store.event(old["event_id"]).kind == "history"

      # nothing is older: the end is not offered
      FakeServer.set_handler(remote, fn _ -> {200, %{"pdus" => []}} end)

      assert {200, %{"chunk" => [], "start" => "d4"} = page} =
               Client.messages(@bob, @room, %{"from" => "d4"})

      refute Map.has_key?(page, "end")

      # not forwards, not a malformed token
      assert {400, _} = Client.messages(@bob, @room, %{"from" => "d5", "dir" => "f"})
      assert {400, _} = Client.messages(@bob, @room, %{"from" => "d0"})
    end

    test "a room that does not show its past to those who join later gives none", %{
      remote: remote,
      room: room
    } do
      hidden =
        FakeServer.event(remote, @version, %{
          "type" => "m.room.history_visibility",
          "state_key" => "",
          "sender" => @carol,
          "room_id" => @room,
          "content" => %{"history_visibility" => "joined"},
          "origin_server_ts" => 1,
          "depth" => 3,
          "prev_events" => [room.pl["event_id"]],
          "auth_events" => [room.create["event_id"], room.pl["event_id"], room.carol["event_id"]]
        })

      Store.accept(@room, hidden,
        state: Map.put(Store.state(@room), {"m.room.history_visibility", ""}, hidden)
      )

      SukhiMatrix.Room.forget(@room)

      FakeServer.set_handler(remote, fn _ -> flunk("nothing is asked") end)
      assert {200, %{"chunk" => []}} = Client.messages(@bob, @room, %{"from" => "d5"})
    end

    test "history is let go after its days, and the stream's old messages only when asked to", %{
      join: join,
      old: old
    } do
      Store.put_history(@room, [old])
      # the history is as old as its record: a day ago
      day = 24 * 60 * 60 * 1000
      now = System.system_time(:millisecond)

      assert Store.drop_history(@room, now - 3 * day) == 0
      assert Store.drop_history(@room, now + day) == 1

      # a message in the stream, old by the clock, an extremity and state are kept
      {200, %{"event_id" => said}} =
        Client.send_event(@bob, @room, "m.room.message", "t1", %{
          "msgtype" => "m.text",
          "body" => "x"
        })

      {200, _} =
        Client.send_event(@bob, @room, "m.room.message", "t2", %{
          "msgtype" => "m.text",
          "body" => "y"
        })

      assert Store.drop_old_messages(@room, now + day) == 1
      assert Store.event(said) == nil
      assert Store.event(join["event_id"]) != nil
      assert [_] = Store.extremities(@room)
    end

    test "the hourly job follows the configuration", %{old: old} do
      Store.put_history(@room, [old])
      assert :ok = perform_job(SukhiMatrix.Federation.Trim, %{})
      # fetched just now: not yet
      assert Store.event(old["event_id"]) != nil

      Application.put_env(:sukhi_matrix, :trim, history_days: -1)
      on_exit(fn -> Application.delete_env(:sukhi_matrix, :trim) end)
      assert :ok = perform_job(SukhiMatrix.Federation.Trim, %{})
      assert Store.event(old["event_id"]) == nil
    end
  end
end
