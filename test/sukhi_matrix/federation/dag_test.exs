# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Federation.DagTest do
  # The room's graph: events that arrive out of order or at the same time,
  # state that has to be resolved, invites and leaves, and what other
  # servers may read.
  use SukhiMatrix.DataCase, async: false

  alias SukhiMatrix.FakeServer
  alias SukhiMatrix.Federation.{Client, Server, Transport.Loopback}
  alias SukhiMatrix.Room.Events
  alias SukhiMatrix.Rules.Sara
  alias SukhiMatrix.{Room, Store}

  @alice "@alice:sukhi.social"
  @mallory "@mallory:remote.test"
  @version "11"
  @sara_bin Path.expand("../../../sara/matrix/runtime/_build/matrix-stateres", __DIR__)

  setup do
    Loopback.reset()
    on_exit(&Loopback.reset/0)
    {:ok, room_id} = Room.create(@alice, version: @version, preset: "public_chat")
    remote = FakeServer.start("remote.test")
    {join, %{status: 200}} = join(remote, room_id)
    {:ok, remote: remote, room_id: room_id, join: join}
  end

  defp seg(s), do: Client.seg(s)

  defp join(remote, room_id) do
    conn =
      FakeServer.call(
        remote,
        "GET",
        "/_matrix/federation/v1/make_join/#{seg(room_id)}/#{seg(@mallory)}?ver=11"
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
        "/_matrix/federation/v2/send_join/#{seg(room_id)}/#{seg(pdu["event_id"])}",
        Server.wire(pdu)
      )

    {pdu, conn}
  end

  defp remote_event(remote, room_id, fields, prev) do
    state = Store.state(room_id)
    prev = List.wrap(prev)

    fields =
      Map.merge(
        %{
          "room_id" => room_id,
          "sender" => @mallory,
          "origin_server_ts" => System.system_time(:millisecond),
          "depth" => (prev |> Enum.map(& &1["depth"]) |> Enum.max()) + 1,
          "prev_events" => Enum.map(prev, & &1["event_id"])
        },
        fields
      )

    fields = Map.put(fields, "auth_events", Events.auth_events(@version, fields, state))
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

  defp say(body),
    do: %{"type" => "m.room.message", "content" => %{"msgtype" => "m.text", "body" => body}}

  defp alice(room_id, fields),
    do: Room.submit(room_id, Map.put(fields, "sender", @alice))

  describe "events that arrive out of order" do
    test "a missing prev event is asked of the server and taken in first", %{
      remote: remote,
      room_id: room_id,
      join: join
    } do
      first = remote_event(remote, room_id, say("one"), join)
      second = remote_event(remote, room_id, say("two"), first)

      FakeServer.set_handler(remote, fn
        %{uri: "/_matrix/federation/v1/get_missing_events/" <> _, body: body} ->
          assert body["latest_events"] == [first["event_id"]]
          assert body["earliest_events"] == [join["event_id"]]
          {200, %{"events" => [Server.wire(first)]}}
      end)

      assert send_pdus(remote, [second]) == %{second["event_id"] => %{}}
      assert Store.event(first["event_id"]).kind == "timeline"
      assert Enum.map(Store.extremities(room_id), & &1.event_id) == [second["event_id"]]
    end

    test "one the server does not give is refused, and nothing of it is kept", %{
      remote: remote,
      room_id: room_id,
      join: join
    } do
      first = remote_event(remote, room_id, say("one"), join)
      second = remote_event(remote, room_id, say("two"), first)

      assert %{"error" => error} = send_pdus(remote, [second])[second["event_id"]]
      assert error =~ "missing_prev_events"
      assert Store.event(second["event_id"]) == nil
    end

    test "a fetched event that is not what was asked for is not taken", %{
      remote: remote,
      room_id: room_id,
      join: join
    } do
      first = remote_event(remote, room_id, say("one"), join)
      second = remote_event(remote, room_id, say("two"), first)
      other = remote_event(remote, room_id, say("other"), join)

      FakeServer.set_handler(remote, fn _ -> {200, %{"events" => [Server.wire(other)]}} end)
      assert %{"error" => _} = send_pdus(remote, [second])[second["event_id"]]
    end
  end

  describe "state that is in conflict" do
    setup do
      File.exists?(@sara_bin) ||
        System.cmd("sh", [Path.expand("../../../sara/matrix/runtime/cc.sh", __DIR__)],
          stderr_to_stdout: true
        )

      :ok
    end

    defp give_power(room_id, join) do
      pl = Store.state(room_id)[{"m.room.power_levels", ""}]["content"]

      {:ok, id} =
        alice(room_id, %{
          "type" => "m.room.power_levels",
          "state_key" => "",
          "content" => put_in(pl, ["users", @mallory], 50)
        })

      assert join
      Store.event(id).pdu
    end

    test "both topics stay in the graph; sara picks the later one", %{
      remote: remote,
      room_id: room_id,
      join: join
    } do
      start_supervised!({Sara, bin: @sara_bin})
      base = give_power(room_id, join)

      {:ok, ours} =
        alice(room_id, %{
          "type" => "m.room.topic",
          "state_key" => "",
          "content" => %{"topic" => "A"}
        })

      theirs =
        remote_event(
          remote,
          room_id,
          %{
            "type" => "m.room.topic",
            "state_key" => "",
            "content" => %{"topic" => "B"},
            "origin_server_ts" => System.system_time(:millisecond) + 60_000
          },
          base
        )

      assert send_pdus(remote, [theirs]) == %{theirs["event_id"] => %{}}

      assert Enum.sort(Enum.map(Store.extremities(room_id), & &1.event_id)) ==
               Enum.sort([ours, theirs["event_id"]])

      assert Store.state(room_id)[{"m.room.topic", ""}]["content"]["topic"] == "B"
      assert {:ok, state} = Room.state(room_id)
      assert state[{"m.room.topic", ""}]["event_id"] == theirs["event_id"]

      # an event of ours goes on from both, and the state stays
      {:ok, next} =
        alice(room_id, %{
          "type" => "m.room.message",
          "content" => %{"msgtype" => "m.text", "body" => "x"}
        })

      assert length(Store.event(next).pdu["prev_events"]) == 2
      assert Store.state(room_id)[{"m.room.topic", ""}]["content"]["topic"] == "B"
    end

    test "without sara, an event that needs it is refused and the room is as it was",
         %{remote: remote, room_id: room_id, join: join} do
      refute Process.whereis(Sara)
      base = give_power(room_id, join)

      {:ok, _} =
        alice(room_id, %{
          "type" => "m.room.topic",
          "state_key" => "",
          "content" => %{"topic" => "A"}
        })

      theirs =
        remote_event(
          remote,
          room_id,
          %{"type" => "m.room.topic", "state_key" => "", "content" => %{"topic" => "B"}},
          base
        )

      assert %{"error" => error} = send_pdus(remote, [theirs])[theirs["event_id"]]
      assert error =~ "no_state_resolution"
      assert Store.event(theirs["event_id"]) == nil
      assert Store.state(room_id)[{"m.room.topic", ""}]["content"]["topic"] == "A"
    end
  end

  describe "a gap that get_missing_events does not cover" do
    setup do
      File.exists?(@sara_bin) ||
        System.cmd("sh", [Path.expand("../../../sara/matrix/runtime/cc.sh", __DIR__)],
          stderr_to_stdout: true
        )

      start_supervised!({Sara, bin: @sara_bin})
      :ok
    end

    test "is filled with the state after the prev event, taken from the server", %{
      remote: remote,
      room_id: room_id,
      join: join
    } do
      pl = Store.state(room_id)[{"m.room.power_levels", ""}]["content"]

      {:ok, base_id} =
        alice(room_id, %{
          "type" => "m.room.power_levels",
          "state_key" => "",
          "content" => put_in(pl, ["users", @mallory], 50)
        })

      base = Store.event(base_id).pdu

      topic =
        remote_event(
          remote,
          room_id,
          %{
            "type" => "m.room.topic",
            "state_key" => "",
            "content" => %{"topic" => "from the gap"}
          },
          base
        )

      msg = remote_event(remote, room_id, say("after the gap"), topic)

      FakeServer.set_handler(remote, fn
        %{uri: "/_matrix/federation/v1/get_missing_events/" <> _} ->
          {200, %{"events" => []}}

        %{uri: "/_matrix/federation/v1/state/" <> _ = uri} ->
          assert uri =~ URI.encode_www_form(topic["event_id"])
          state = Map.values(Store.state(room_id)) ++ [topic]
          {200, %{"pdus" => Enum.map(state, &Server.wire/1), "auth_chain" => []}}
      end)

      assert send_pdus(remote, [msg]) == %{msg["event_id"] => %{}}
      assert Store.event(topic["event_id"]).kind == "outlier"
      assert Store.event(msg["event_id"]).kind == "timeline"
      assert Store.state(room_id)[{"m.room.topic", ""}]["content"]["topic"] == "from the gap"

      assert Enum.sort(Enum.map(Store.extremities(room_id), & &1.event_id)) ==
               Enum.sort([base_id, msg["event_id"]])

      assert join
    end

    test "a state that is not authorised, or a server that gives none, leaves the event out", %{
      remote: remote,
      room_id: room_id,
      join: join
    } do
      topic =
        remote_event(
          remote,
          room_id,
          %{"type" => "m.room.topic", "state_key" => "", "content" => %{"topic" => "x"}},
          join
        )

      msg = remote_event(remote, room_id, say("after"), topic)

      FakeServer.set_handler(remote, fn
        %{uri: "/_matrix/federation/v1/get_missing_events/" <> _} -> {200, %{"events" => []}}
        _ -> {404, %{}}
      end)

      assert %{"error" => error} = send_pdus(remote, [msg])[msg["event_id"]]
      assert error =~ "missing_prev_events"

      # mallory has no power to set a topic: the state the server gives is not authorised
      FakeServer.set_handler(remote, fn
        %{uri: "/_matrix/federation/v1/get_missing_events/" <> _} ->
          {200, %{"events" => []}}

        _ ->
          {200,
           %{
             "pdus" => Enum.map(Map.values(Store.state(room_id)) ++ [topic], &Server.wire/1),
             "auth_chain" => []
           }}
      end)

      assert %{"error" => _} = send_pdus(remote, [msg])[msg["event_id"]]
      assert Store.event(msg["event_id"]) == nil
    end
  end

  describe "a server leaves" do
    test "make_leave and send_leave take its user out", %{remote: remote, room_id: room_id} do
      conn =
        FakeServer.call(
          remote,
          "GET",
          "/_matrix/federation/v1/make_leave/#{seg(room_id)}/#{seg(@mallory)}"
        )

      assert conn.status == 200
      %{"event" => template} = FakeServer.json(conn)
      assert template["content"] == %{"membership" => "leave"}

      pdu =
        FakeServer.event(
          remote,
          @version,
          Map.put(template, "origin_server_ts", System.system_time(:millisecond))
        )

      path = "/_matrix/federation/v2/send_leave/#{seg(room_id)}/#{seg(pdu["event_id"])}"
      conn = FakeServer.call(remote, "PUT", path, Server.wire(pdu))

      assert conn.status == 200, conn.resp_body
      assert FakeServer.json(conn) == %{}
      refute @mallory in Store.joined_users(room_id)
      assert Store.state(room_id)[{"m.room.member", @mallory}]["content"]["membership"] == "leave"
    end
  end

  describe "invites" do
    setup do
      Req.Test.stub(SukhiMatrix.Auth, fn
        %{request_path: "/oauth/resource/users/bob"} = conn ->
          Req.Test.json(conn, %{"username" => "bob"})

        conn ->
          Plug.Conn.send_resp(conn, 404, "")
      end)
    end

    defp invite_event(remote, room_id, target) do
      FakeServer.event(remote, @version, %{
        "type" => "m.room.member",
        "sender" => @mallory,
        "state_key" => target,
        "content" => %{"membership" => "invite"},
        "room_id" => room_id,
        "origin_server_ts" => System.system_time(:millisecond),
        "depth" => 3,
        "prev_events" => ["$prev"],
        "auth_events" => ["$a"]
      })
    end

    test "an invite for one of ours to a room we are not in is signed by us and kept", %{
      remote: remote
    } do
      room_id = "!abc:remote.test"
      pdu = invite_event(remote, room_id, "@bob:sukhi.social")

      stripped = [
        %{
          "type" => "m.room.name",
          "state_key" => "",
          "sender" => @mallory,
          "content" => %{"name" => "Remote room"}
        }
      ]

      path = "/_matrix/federation/v2/invite/#{seg(room_id)}/#{seg(pdu["event_id"])}"

      conn =
        FakeServer.call(remote, "PUT", path, %{
          "room_version" => @version,
          "event" => Server.wire(pdu),
          "invite_room_state" => stripped
        })

      assert conn.status == 200, conn.resp_body
      %{"event" => signed} = FakeServer.json(conn)

      assert Map.keys(signed["signatures"]) |> Enum.sort() == ["remote.test", "sukhi.social"]

      public =
        SukhiMatrix.ServerKeys.document()["verify_keys"]
        |> Enum.at(0)
        |> elem(1)
        |> Map.fetch!("key")

      {:ok, redacted} = Polyjuice.Util.RoomVersion.redact(@version, signed)
      [{key_id, _}] = Map.to_list(signed["signatures"]["sukhi.social"])
      "ed25519:" <> v = key_id

      assert Polyjuice.Util.JSON.signed?(
               redacted,
               "sukhi.social",
               Polyjuice.Util.Ed25519.VerifyKey.from_base64(public, v)
             )

      assert [{^room_id, "invite", _}] = Store.memberships("@bob:sukhi.social")
      record = Store.event(pdu["event_id"])
      assert record.pdu["unsigned"]["invite_room_state"] == stripped
    end

    test "an invite for someone who is not here, one not from the inviter's server, or one signed wrongly is refused",
         %{remote: remote} do
      room_id = "!abc:remote.test"

      go = fn pdu, version ->
        path = "/_matrix/federation/v2/invite/#{seg(room_id)}/#{seg(pdu["event_id"])}"

        FakeServer.call(remote, "PUT", path, %{
          "room_version" => version,
          "event" => Server.wire(pdu)
        }).status
      end

      assert go.(invite_event(remote, room_id, "@nobody:sukhi.social"), @version) == 404
      assert go.(invite_event(remote, room_id, "@bob:elsewhere.test"), @version) == 400
      assert go.(invite_event(remote, room_id, "@bob:sukhi.social"), "1") == 400

      stranger = FakeServer.start("stranger.test")
      Loopback.register("remote.test", fn _ -> {200, FakeServer.key_document(remote)} end)

      forged =
        FakeServer.event(
          stranger,
          @version,
          Map.put(
            Map.take(
              invite_event(remote, room_id, "@bob:sukhi.social"),
              ~w(type state_key content room_id origin_server_ts depth prev_events auth_events)
            ),
            "sender",
            @mallory
          )
        )

      assert go.(forged, @version) == 403
      assert Store.memberships("@bob:sukhi.social") == []
    end
  end

  describe "what a server in the room may read" do
    test "state, state_ids and event at an event", %{remote: remote, room_id: room_id, join: join} do
      id = join["event_id"]

      conn =
        FakeServer.call(
          remote,
          "GET",
          "/_matrix/federation/v1/state_ids/#{seg(room_id)}?event_id=#{seg(id)}"
        )

      assert conn.status == 200
      %{"pdu_ids" => ids, "auth_chain_ids" => chain} = FakeServer.json(conn)
      assert id in ids
      assert is_list(chain)

      conn =
        FakeServer.call(
          remote,
          "GET",
          "/_matrix/federation/v1/state/#{seg(room_id)}?event_id=#{seg(id)}"
        )

      assert %{"pdus" => pdus, "auth_chain" => _} = FakeServer.json(conn)
      assert length(pdus) == length(ids)

      conn = FakeServer.call(remote, "GET", "/_matrix/federation/v1/event/#{seg(id)}")

      assert %{"origin" => "sukhi.social", "pdus" => [%{"type" => "m.room.member"}]} =
               FakeServer.json(conn)
    end

    test "backfill goes back from the events given, newest first", %{
      remote: remote,
      room_id: room_id
    } do
      {:ok, one} = alice(room_id, say("1"))
      {:ok, two} = alice(room_id, say("2"))
      path = "/_matrix/federation/v1/backfill/#{seg(room_id)}?limit=2&v=#{seg(two)}"
      conn = FakeServer.call(remote, "GET", path)
      assert conn.status == 200, conn.resp_body
      bodies = for %{"content" => %{"body" => b}} <- FakeServer.json(conn)["pdus"], do: b
      assert bodies == ["2", "1"]
      assert one
    end

    test "get_missing_events between two events, oldest first", %{
      remote: remote,
      room_id: room_id,
      join: join
    } do
      {:ok, one} = alice(room_id, say("1"))
      {:ok, two} = alice(room_id, say("2"))
      {:ok, three} = alice(room_id, say("3"))

      body = %{"earliest_events" => [join["event_id"]], "latest_events" => [three], "limit" => 10}

      conn =
        FakeServer.call(
          remote,
          "POST",
          "/_matrix/federation/v1/get_missing_events/#{seg(room_id)}",
          body
        )

      events = FakeServer.json(conn)["events"]

      assert [
               %{"content" => %{"body" => "1"}},
               %{"content" => %{"body" => "2"}},
               %{"content" => %{"body" => "3"}}
             ] = events

      assert one && two
    end

    test "a server that is not in the room reads nothing of it", %{room_id: room_id, join: join} do
      stranger = FakeServer.start("stranger.test")

      conn =
        FakeServer.call(
          stranger,
          "GET",
          "/_matrix/federation/v1/state_ids/#{seg(room_id)}?event_id=#{seg(join["event_id"])}"
        )

      assert conn.status == 403

      conn =
        FakeServer.call(stranger, "GET", "/_matrix/federation/v1/event/#{seg(join["event_id"])}")

      assert conn.status == 403
    end
  end
end
