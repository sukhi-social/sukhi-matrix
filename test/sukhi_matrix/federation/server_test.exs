# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Federation.ServerTest do
  # Another server joins a room of ours, writes in it, and is written to.
  use SukhiMatrix.DataCase, async: false
  use Oban.Testing, repo: SukhiMatrix.Repo

  alias SukhiMatrix.FakeServer
  alias SukhiMatrix.Federation.{Outbox, Sender, Transport.Loopback}
  alias SukhiMatrix.Room.Events
  alias SukhiMatrix.{Room, Store}

  @alice "@alice:sukhi.social"
  @mallory "@mallory:remote.test"
  @version "11"

  setup do
    Loopback.reset()
    on_exit(&Loopback.reset/0)
    {:ok, room_id} = Room.create(@alice, version: @version, preset: "public_chat")
    {:ok, remote: FakeServer.start("remote.test"), room_id: room_id}
  end

  defp seg(s), do: SukhiMatrix.Federation.Client.seg(s)
  defp wire(pdu), do: SukhiMatrix.Federation.Server.wire(pdu)

  # make_join, fill in, send_join: `{join_event, response}`
  defp join(remote, room_id, user \\ @mallory) do
    conn =
      FakeServer.call(
        remote,
        "GET",
        "/_matrix/federation/v1/make_join/#{seg(room_id)}/#{seg(user)}?ver=10&ver=11"
      )

    assert conn.status == 200, conn.resp_body
    %{"event" => template, "room_version" => @version} = FakeServer.json(conn)

    fields =
      template
      |> Map.put("origin", remote.name)
      |> Map.put("origin_server_ts", System.system_time(:millisecond))
      |> put_in(["content", "displayname"], "Mallory")

    pdu = FakeServer.event(remote, @version, fields)

    conn =
      FakeServer.call(
        remote,
        "PUT",
        "/_matrix/federation/v2/send_join/#{seg(room_id)}/#{seg(pdu["event_id"])}",
        wire(pdu)
      )

    {pdu, conn}
  end

  # An event of the remote's, after `prev`, authorised by what the room holds now.
  defp remote_event(remote, room_id, fields, prev \\ nil) do
    state = Store.state(room_id)
    prev = prev || Enum.map(Store.extremities(room_id), & &1.pdu)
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

  defp sent_requests(acc \\ []) do
    receive do
      {:fed_request, _, request} -> sent_requests([request | acc])
    after
      0 ->
        acc
        |> Enum.reverse()
        |> Enum.filter(&String.starts_with?(&1.uri, "/_matrix/federation/v1/send"))
    end
  end

  defp message(body),
    do: %{"type" => "m.room.message", "content" => %{"msgtype" => "m.text", "body" => body}}

  defp send_pdus(remote, pdus) do
    body = %{
      "origin" => remote.name,
      "origin_server_ts" => 1,
      "pdus" => Enum.map(pdus, &wire/1),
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

  describe "a server joins" do
    test "make_join then send_join puts its user in the room, and answers with the room's state",
         %{remote: remote, room_id: room_id} do
      {join, conn} = join(remote, room_id)
      assert conn.status == 200, conn.resp_body
      body = FakeServer.json(conn)

      assert body["members_omitted"] == false
      types = for e <- body["state"], do: e["type"]
      assert "m.room.create" in types and "m.room.power_levels" in types
      assert Enum.all?(body["state"], &(not Map.has_key?(&1, "event_id")))
      assert "sukhi.social" in body["servers_in_room"]

      state = Store.state(room_id)
      assert state[{"m.room.member", @mallory}]["event_id"] == join["event_id"]
      assert Enum.map(Store.extremities(room_id), & &1.event_id) == [join["event_id"]]
      assert @mallory in Store.joined_users(room_id)
    end

    test "a user of another server cannot be joined by this one", %{
      remote: remote,
      room_id: room_id
    } do
      conn =
        FakeServer.call(
          remote,
          "GET",
          "/_matrix/federation/v1/make_join/#{seg(room_id)}/#{seg("@x:elsewhere.test")}?ver=11"
        )

      assert conn.status == 403
    end

    test "a room version the server cannot do is told apart", %{remote: remote, room_id: room_id} do
      conn =
        FakeServer.call(
          remote,
          "GET",
          "/_matrix/federation/v1/make_join/#{seg(room_id)}/#{seg(@mallory)}?ver=5"
        )

      assert conn.status == 400

      assert %{"errcode" => "M_INCOMPATIBLE_ROOM_VERSION", "room_version" => @version} =
               FakeServer.json(conn)
    end

    test "a room that is invite only does not let anyone in", %{remote: remote} do
      {:ok, private} = Room.create(@alice, version: @version, preset: "private_chat")

      conn =
        FakeServer.call(
          remote,
          "GET",
          "/_matrix/federation/v1/make_join/#{seg(private)}/#{seg(@mallory)}?ver=11"
        )

      assert conn.status == 403
    end

    test "a join signed by another key is refused and changes nothing", %{
      remote: remote,
      room_id: room_id
    } do
      other = FakeServer.start("remote.test")
      Loopback.register("remote.test", fn _ -> {200, FakeServer.key_document(remote)} end)

      conn =
        FakeServer.call(
          remote,
          "GET",
          "/_matrix/federation/v1/make_join/#{seg(room_id)}/#{seg(@mallory)}?ver=11"
        )

      %{"event" => template} = FakeServer.json(conn)
      pdu = FakeServer.event(other, @version, Map.put(template, "origin_server_ts", 1))

      conn =
        FakeServer.call(
          remote,
          "PUT",
          "/_matrix/federation/v2/send_join/#{seg(room_id)}/#{seg(pdu["event_id"])}",
          wire(pdu)
        )

      assert conn.status == 403
      refute @mallory in Store.joined_users(room_id)
    end
  end

  describe "a third server" do
    test "is told of a join through us, by us, and not the server that joined", %{
      remote: remote,
      room_id: room_id
    } do
      {_, %{status: 200}} = join(remote, room_id)
      second = FakeServer.start("second.test")
      {eve, %{status: 200}} = join(second, room_id, "@eve:second.test")

      assert [%{event_id: id, destination: "remote.test"}] = Outbox.pending("remote.test")
      assert id == eve["event_id"]
      assert Outbox.pending("second.test") == []
    end
  end

  describe "events from a server in the room" do
    setup %{remote: remote, room_id: room_id} do
      {join, %{status: 200}} = join(remote, room_id)
      {:ok, join: join}
    end

    test "a message is taken in and sits after the join", %{remote: remote, room_id: room_id} do
      msg = remote_event(remote, room_id, message("こんにちは"))
      assert send_pdus(remote, [msg]) == %{msg["event_id"] => %{}}

      record = Store.event(msg["event_id"])
      assert record.kind == "timeline"
      assert record.pdu["content"]["body"] == "こんにちは"
      refute Map.has_key?(record.pdu, "unsigned")
      assert Enum.map(Store.extremities(room_id), & &1.event_id) == [msg["event_id"]]

      # sent again: no harm
      assert send_pdus(remote, [msg]) == %{msg["event_id"] => %{}}
    end

    test "its content as hashed: an altered body is kept redacted", %{
      remote: remote,
      room_id: room_id
    } do
      msg = remote_event(remote, room_id, message("original"))
      altered = put_in(msg, ["content", "body"], "altered")

      assert send_pdus(remote, [altered]) == %{msg["event_id"] => %{}}
      assert Store.event(msg["event_id"]).pdu["content"] == %{}
    end

    test "a bad signature is refused", %{remote: remote, room_id: room_id} do
      stranger = FakeServer.start("stranger.test")
      Loopback.register("remote.test", fn _ -> {200, FakeServer.key_document(remote)} end)

      forged =
        remote_event(remote, room_id, message("hi"))
        |> Map.put(
          "signatures",
          FakeServer.event(stranger, @version, %{
            "type" => "x",
            "sender" => "@a:stranger.test",
            "content" => %{},
            "room_id" => room_id,
            "depth" => 1,
            "prev_events" => [],
            "auth_events" => [],
            "origin_server_ts" => 1
          })["signatures"]
        )

      assert [{_, %{"error" => error}}] = Map.to_list(send_pdus(remote, [forged]))
      assert error =~ "bad_signature"
    end

    test "an event the room's rules do not allow is refused", %{remote: remote, room_id: room_id} do
      # mallory has no power to rename the room
      rename =
        remote_event(remote, room_id, %{
          "type" => "m.room.name",
          "state_key" => "",
          "content" => %{"name" => "mine"}
        })

      assert %{"error" => _} = send_pdus(remote, [rename])[rename["event_id"]]
      assert Store.event(rename["event_id"]) == nil
      refute Store.state(room_id)[{"m.room.name", ""}]["content"]["name"] == "mine"
    end

    test "a user who is not in the room cannot write in it", %{remote: remote, room_id: room_id} do
      msg = remote_event(remote, room_id, Map.put(message("hi"), "sender", "@nobody:remote.test"))
      assert %{"error" => _} = send_pdus(remote, [msg])[msg["event_id"]]
    end

    test "a room we are not in, or do not know, is not written to", %{
      remote: remote,
      room_id: room_id
    } do
      msg =
        remote_event(remote, room_id, Map.put(message("hi"), "room_id", "!nowhere:sukhi.social"))

      assert %{"error" => _} =
               send_pdus(remote, [msg])[msg["event_id"]] || send_pdus(remote, [msg])["$unknown"]
    end

    test "a message at the same time as ours: both stay, the room goes on from both", %{
      remote: remote,
      room_id: room_id,
      join: join
    } do
      {:ok, ours} =
        Room.submit(room_id, %{
          "type" => "m.room.message",
          "sender" => @alice,
          "content" => %{"msgtype" => "m.text", "body" => "a"}
        })

      theirs = remote_event(remote, room_id, message("b"), join)

      assert send_pdus(remote, [theirs]) == %{theirs["event_id"] => %{}}
      ids = Enum.sort(Enum.map(Store.extremities(room_id), & &1.event_id))
      assert ids == Enum.sort([ours, theirs["event_id"]])

      # the next event of ours follows both
      {:ok, next} =
        Room.submit(room_id, %{
          "type" => "m.room.message",
          "sender" => @alice,
          "content" => %{"msgtype" => "m.text", "body" => "c"}
        })

      assert Enum.sort(Store.event(next).pdu["prev_events"]) == ids
      assert Enum.map(Store.extremities(room_id), & &1.event_id) == [next]
    end
  end

  describe "events we send" do
    setup %{remote: remote, room_id: room_id} do
      {join, %{status: 200}} = join(remote, room_id)
      {:ok, join: join}
    end

    @args %{"dest" => "remote.test", "origin" => "sukhi.social"}

    defp say!(room_id, body) do
      {:ok, id} =
        Room.submit(room_id, %{
          "type" => "m.room.message",
          "sender" => @alice,
          "content" => %{"msgtype" => "m.text", "body" => body}
        })

      id
    end

    test "a local event is kept with its row and its job, and sent signed", %{
      remote: remote,
      room_id: room_id
    } do
      event_id = say!(room_id, "hello")

      assert [%{kind: "pdu", event_id: ^event_id, origin: "sukhi.social"}] =
               Outbox.pending("remote.test")

      assert [%{args: @args}] = all_enqueued(worker: Sender)

      FakeServer.set_handler(remote, fn _ -> {200, %{"pdus" => %{event_id => %{}}}} end)
      assert :ok = perform_job(Sender, @args)

      assert [request] = sent_requests()
      assert %{method: "PUT", uri: "/_matrix/federation/v1/send/" <> _ = uri} = request
      assert request.body["origin"] == "sukhi.social"
      assert [pdu] = request.body["pdus"]
      assert pdu["content"]["body"] == "hello"
      refute Map.has_key?(pdu, "event_id")
      assert Outbox.pending("remote.test") == []

      # its header is checked against our published key, as the remote would
      {:ok, params} =
        SukhiMatrix.Federation.XMatrix.parse(
          request.headers
          |> List.keyfind("authorization", 0)
          |> elem(1)
        )

      public = SukhiMatrix.ServerKeys.document()["verify_keys"][params.key]["key"]
      assert SukhiMatrix.Federation.XMatrix.verify?(params, "PUT", uri, request.body, public)
      assert params.destination == "remote.test"
    end

    test "there is one job waiting for a server, however many events", %{room_id: room_id} do
      for n <- 1..3, do: say!(room_id, "m#{n}")
      assert [_] = all_enqueued(worker: Sender)
      assert length(Outbox.pending("remote.test")) == 3
    end

    test "events go in order, 50 to a transaction", %{remote: remote, room_id: room_id} do
      ids = for n <- 1..60, do: say!(room_id, "m#{n}")
      FakeServer.set_handler(remote, fn _ -> {200, %{"pdus" => %{}}} end)

      assert :ok = perform_job(Sender, @args)

      bodies =
        for %{uri: "/_matrix/federation/v1/send/" <> _, body: body} <- sent_requests(),
            do: body["pdus"]

      assert [first, second] = bodies
      assert length(first) == 50 and length(second) == 10
      assert Enum.map(first ++ second, & &1["content"]["body"]) == for(n <- 1..60, do: "m#{n}")
      assert length(ids) == 60
      assert Outbox.pending("remote.test") == []
    end

    test "the same transaction is sent again after a failure, before anything else", %{
      remote: remote,
      room_id: room_id
    } do
      say!(room_id, "first")
      FakeServer.set_handler(remote, fn _ -> {502, %{}} end)
      assert {:error, {:status, 502}} = perform_job(Sender, @args)

      # something new is made while the first waits
      say!(room_id, "second")
      FakeServer.set_handler(remote, fn _ -> {200, %{"pdus" => %{}}} end)
      assert :ok = perform_job(Sender, @args)

      sent =
        for %{uri: "/_matrix/federation/v1/send/" <> _ = uri, body: b} <- sent_requests(),
            do: {uri, b["pdus"]}

      assert [
               {uri1, [%{"content" => %{"body" => "first"}}]},
               {uri1_again, [%{"content" => %{"body" => "first"}}]},
               {uri2, [%{"content" => %{"body" => "second"}}]}
             ] = sent

      assert uri1 == uri1_again
      assert uri2 != uri1
    end

    test "a batch in flight keeps another job from sending past it", %{
      remote: remote,
      room_id: room_id
    } do
      say!(room_id, "x")
      assert {:ok, _txn, [_]} = Outbox.claim("sukhi.social", "remote.test")
      assert :busy = Outbox.claim("sukhi.social", "remote.test")
      assert {:snooze, 5} = perform_job(Sender, @args)

      assert sent_requests()
             |> Enum.filter(&String.starts_with?(&1.uri, "/_matrix/federation/v1/send")) == []

      assert remote
    end

    test "a server that refuses an event, or a transaction, is not asked again", %{
      remote: remote,
      room_id: room_id
    } do
      event_id = say!(room_id, "x")

      FakeServer.set_handler(remote, fn _ ->
        {200, %{"pdus" => %{event_id => %{"error" => "no"}}}}
      end)

      assert :ok = perform_job(Sender, @args)
      assert Outbox.pending("remote.test") == []

      say!(room_id, "y")
      FakeServer.set_handler(remote, fn _ -> {403, %{}} end)
      assert :ok = perform_job(Sender, @args)
      assert Outbox.pending("remote.test") == []
    end

    test "a server that has not answered in the last try has what waits for it dropped", %{
      remote: remote,
      room_id: room_id
    } do
      say!(room_id, "x")
      FakeServer.set_handler(remote, fn _ -> {500, %{}} end)
      assert {:error, _} = perform_job(Sender, @args, attempt: 19)
      assert length(Outbox.pending("remote.test")) == 1
      assert {:cancel, {:status, 500}} = perform_job(Sender, @args, attempt: 20)
      assert Outbox.pending("remote.test") == []
    end

    test "ephemeral events go with the events and are not sent once they are stale", %{
      remote: remote,
      room_id: room_id
    } do
      Outbox.edu(
        "sukhi.social",
        ["remote.test", "sukhi.social"],
        "m.typing",
        %{"room_id" => room_id, "user_id" => @alice, "typing" => true},
        ttl_ms: 60_000
      )

      Outbox.edu("sukhi.social", ["remote.test"], "m.typing", %{"stale" => true}, ttl_ms: -1)
      assert length(Outbox.pending("remote.test")) == 2

      FakeServer.set_handler(remote, fn _ -> {200, %{"pdus" => %{}}} end)
      assert :ok = perform_job(Sender, @args)

      assert [
               %{
                 body: %{
                   "pdus" => [],
                   "edus" => [%{"edu_type" => "m.typing", "content" => %{"typing" => true}}]
                 }
               }
             ] =
               sent_requests()
               |> Enum.filter(&String.starts_with?(&1.uri, "/_matrix/federation/v1/send"))
    end

    test "the event and its rows are one write: if the rows fail, there is no event", %{
      remote: remote,
      room_id: room_id
    } do
      msg = remote_event(remote, room_id, message("x"))

      assert_raise RuntimeError, fn ->
        Store.accept(room_id, msg, also: [fn _repo -> raise "the outbox is not writable" end])
      end

      assert Store.event(msg["event_id"]) == nil
    end

    test "backoff grows and stops growing" do
      assert Sender.backoff(%Oban.Job{attempt: 1}) == 30
      assert Sender.backoff(%Oban.Job{attempt: 2}) == 60
      assert Sender.backoff(%Oban.Job{attempt: 19}) == 6 * 3600
    end

    test "nothing is queued for a room with only our own users" do
      {:ok, solo} = Room.create(@alice, version: @version)
      before = length(Outbox.pending("remote.test"))
      say!(solo, "x")
      assert length(Outbox.pending("remote.test")) == before
    end
  end
end
