# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Federation.EduTest do
  # What servers tell each other that is not an event: typing, receipts,
  # to-device messages, device lists, and the keys they ask for.
  use SukhiMatrix.DataCase, async: false
  use Oban.Testing, repo: SukhiMatrix.Repo

  alias Polyjuice.Util.Ed25519.SigningKey
  alias SukhiMatrix.Client.{Ephemeral, Keys}
  alias SukhiMatrix.Federation.{Client, Outbox, Server, Transport.Loopback}
  alias SukhiMatrix.Store.Keys, as: KeyStore
  alias SukhiMatrix.Store.Receipts
  alias SukhiMatrix.{Auth, FakeServer, Room, Typing}

  @alice_id "@alice:sukhi.social"
  @alice %Auth{user_id: @alice_id, device_id: "ALICEPHONE", sub: "alice"}
  @mallory "@mallory:remote.test"
  @version "11"

  setup do
    Loopback.reset()
    on_exit(&Loopback.reset/0)
    {:ok, room_id} = Room.create(@alice_id, version: @version, preset: "public_chat")
    remote = FakeServer.start("remote.test")
    join(remote, room_id)
    {:ok, remote: remote, room_id: room_id}
  end

  defp join(remote, room_id) do
    seg = &Client.seg/1

    conn =
      FakeServer.call(
        remote,
        "GET",
        "/_matrix/federation/v1/make_join/#{seg.(room_id)}/#{seg.(@mallory)}?ver=11"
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
        "/_matrix/federation/v2/send_join/#{seg.(room_id)}/#{seg.(pdu["event_id"])}",
        Server.wire(pdu)
      )

    assert conn.status == 200, conn.resp_body
    pdu
  end

  defp send_edus(remote, edus) do
    body = %{"origin" => remote.name, "origin_server_ts" => 1, "pdus" => [], "edus" => edus}

    conn =
      FakeServer.call(
        remote,
        "PUT",
        "/_matrix/federation/v1/send/t#{System.unique_integer([:positive])}",
        body
      )

    assert conn.status == 200, conn.resp_body
  end

  defp edu(type, content), do: %{"edu_type" => type, "content" => content}

  defp keypair do
    {pub, seed} = :crypto.generate_key(:eddsa, :ed25519)
    {Base.encode64(pub, padding: false), seed}
  end

  defp sign(object, user, seed, name) do
    {:ok, signed} =
      Polyjuice.Util.JSON.sign(
        object,
        user,
        SigningKey.from_base64(Base.encode64(seed, padding: false), name)
      )

    signed
  end

  defp device_keys(user, device) do
    {pub, seed} = keypair()

    %{
      "user_id" => user,
      "device_id" => device,
      "algorithms" => ["m.olm.v1.curve25519-aes-sha2"],
      "keys" => %{("curve25519:" <> device) => "curve-" <> device, ("ed25519:" <> device) => pub}
    }
    |> sign(user, seed, device)
  end

  defp upload!(who) do
    keys = device_keys(who.user_id, who.device_id)
    assert {200, _} = Keys.upload(who, %{"device_keys" => keys})
    keys
  end

  defp edus_for(dest) do
    for %{kind: "edu"} = row <- Outbox.pending(dest), do: row.edu
  end

  describe "taken in" do
    test "typing of a user of that server in the room", %{remote: remote, room_id: room_id} do
      send_edus(remote, [
        edu("m.typing", %{"room_id" => room_id, "user_id" => @mallory, "typing" => true})
      ])

      assert %{^room_id => {[@mallory], _}} = Typing.changed([room_id], nil)

      send_edus(remote, [
        edu("m.typing", %{"room_id" => room_id, "user_id" => @mallory, "typing" => false})
      ])

      refute match?({[_ | _], _}, Typing.changed([room_id], nil)[room_id])
    end

    test "typing of a user of another server, or not in the room, is let go", %{
      remote: remote,
      room_id: room_id
    } do
      send_edus(remote, [
        edu("m.typing", %{"room_id" => room_id, "user_id" => "@x:other.test", "typing" => true}),
        edu("m.typing", %{
          "room_id" => room_id,
          "user_id" => "@nobody:remote.test",
          "typing" => true
        }),
        edu("m.typing", %{
          "room_id" => "!none:sukhi.social",
          "user_id" => @mallory,
          "typing" => true
        }),
        %{"nonsense" => true}
      ])

      assert Typing.changed([room_id], nil) |> Map.get(room_id, {[], nil}) |> elem(0) == []
    end

    test "a read receipt for an event we have", %{remote: remote, room_id: room_id} do
      {:ok, event_id} =
        Room.submit(room_id, %{
          "type" => "m.room.message",
          "sender" => @alice_id,
          "content" => %{"msgtype" => "m.text", "body" => "hi"}
        })

      send_edus(remote, [
        edu("m.receipt", %{
          room_id => %{
            "m.read" => %{
              @mallory => %{"event_ids" => [event_id, "$unknown"], "data" => %{"ts" => 12345}}
            },
            "m.read.private" => %{
              @mallory => %{"event_ids" => [event_id], "data" => %{"ts" => 1}}
            }
          }
        })
      ])

      assert [%{user_id: @mallory, event_id: ^event_id, ts: 12345, receipt_type: "m.read"}] =
               Receipts.receipts([room_id], nil)
    end

    test "a receipt of a user who is not of that server is let go", %{
      remote: remote,
      room_id: room_id
    } do
      {:ok, event_id} =
        Room.submit(room_id, %{
          "type" => "m.room.message",
          "sender" => @alice_id,
          "content" => %{"msgtype" => "m.text", "body" => "hi"}
        })

      send_edus(remote, [
        edu("m.receipt", %{
          room_id => %{"m.read" => %{@alice_id => %{"event_ids" => [event_id], "data" => %{}}}}
        })
      ])

      assert Receipts.receipts([room_id], nil) == []
    end

    test "to-device messages for our users, once", %{remote: remote} do
      upload!(@alice)

      message = fn id ->
        edu("m.direct_to_device", %{
          "sender" => @mallory,
          "type" => "m.room_key_request",
          "message_id" => id,
          "messages" => %{@alice_id => %{"*" => %{"action" => "request"}}}
        })
      end

      send_edus(remote, [message.("m1"), message.("m1")])

      assert [%{event_type: "m.room_key_request", sender: @mallory}] =
               KeyStore.to_device(@alice_id, "ALICEPHONE")

      # a sender of another server is let go
      send_edus(remote, [
        edu("m.direct_to_device", %{
          "sender" => "@x:other.test",
          "type" => "m.dummy",
          "message_id" => "m2",
          "messages" => %{@alice_id => %{"*" => %{}}}
        })
      ])

      assert length(KeyStore.to_device(@alice_id, "ALICEPHONE")) == 1
    end

    test "a device list update keeps the keys, and a deletion forgets them", %{remote: remote} do
      keys = device_keys(@mallory, "MALLORYPHONE")

      send_edus(remote, [
        edu("m.device_list_update", %{
          "user_id" => @mallory,
          "device_id" => "MALLORYPHONE",
          "stream_id" => 1,
          "prev_id" => [],
          "keys" => keys
        })
      ])

      assert %{keys: ^keys} = KeyStore.device_keys(@mallory, "MALLORYPHONE")

      # of another server's user: let go
      send_edus(remote, [
        edu("m.device_list_update", %{
          "user_id" => "@x:other.test",
          "device_id" => "D",
          "stream_id" => 1,
          "prev_id" => [],
          "keys" => device_keys("@x:other.test", "D")
        })
      ])

      assert KeyStore.device_keys("@x:other.test", "D") == nil

      send_edus(remote, [
        edu("m.device_list_update", %{
          "user_id" => @mallory,
          "device_id" => "MALLORYPHONE",
          "stream_id" => 2,
          "prev_id" => [1],
          "deleted" => true
        })
      ])

      assert KeyStore.device_keys(@mallory, "MALLORYPHONE") == nil
    end

    test "a signing key update keeps the master and self-signing keys", %{remote: remote} do
      {m, _} = keypair()
      {s, _} = keypair()

      master = %{
        "user_id" => @mallory,
        "usage" => ["master"],
        "keys" => %{("ed25519:" <> m) => m}
      }

      self_signing = %{
        "user_id" => @mallory,
        "usage" => ["self_signing"],
        "keys" => %{("ed25519:" <> s) => s}
      }

      send_edus(remote, [
        edu("m.signing_key_update", %{
          "user_id" => @mallory,
          "master_key" => master,
          "self_signing_key" => self_signing
        })
      ])

      kept = KeyStore.cross_signing_keys_of(@mallory)
      assert kept["master"].key == master
      assert kept["self_signing"].key == self_signing
    end
  end

  describe "sent" do
    test "our user typing goes to the servers of the room", %{room_id: room_id} do
      assert {200, _} = Ephemeral.typing(@alice, room_id, @alice_id, %{"typing" => true})
      assert [%{"edu_type" => "m.typing", "content" => content}] = edus_for("remote.test")
      assert content == %{"room_id" => room_id, "user_id" => @alice_id, "typing" => true}
      assert [%{expires_ms: at}] = Outbox.pending("remote.test")
      assert at > System.system_time(:millisecond)
      assert_enqueued(worker: SukhiMatrix.Federation.Sender)
    end

    test "our user's read receipt", %{room_id: room_id} do
      {:ok, event_id} =
        Room.submit(room_id, %{
          "type" => "m.room.message",
          "sender" => @alice_id,
          "content" => %{"msgtype" => "m.text", "body" => "hi"}
        })

      assert {200, _} = Ephemeral.receipt(@alice, room_id, "m.read", event_id, %{})
      assert {200, _} = Ephemeral.receipt(@alice, room_id, "m.read.private", event_id, %{})

      assert [%{"edu_type" => "m.receipt", "content" => %{^room_id => %{"m.read" => users}}}] =
               edus_for("remote.test")

      assert %{@alice_id => %{"event_ids" => [^event_id], "data" => %{"ts" => _}}} = users
    end

    test "a message to a remote user's device", %{room_id: _} do
      body = %{"messages" => %{@mallory => %{"*" => %{"hello" => "you"}}}}
      assert {200, _} = Keys.send_to_device(@alice, "m.dummy", "txn1", body)

      assert [%{"edu_type" => "m.direct_to_device", "content" => content}] =
               edus_for("remote.test")

      assert %{"sender" => @alice_id, "type" => "m.dummy", "messages" => messages} = content
      assert messages == body["messages"]
      assert is_binary(content["message_id"])
    end

    test "new device keys, a signed-out device, and cross-signing keys are told", %{} do
      keys = upload!(@alice)

      assert [%{"edu_type" => "m.device_list_update", "content" => content}] =
               edus_for("remote.test")

      assert %{"user_id" => @alice_id, "device_id" => "ALICEPHONE", "keys" => ^keys} = content

      Keys.device_gone(@alice_id, "ALICEPHONE")

      assert [_, %{"content" => %{"deleted" => true, "device_id" => "ALICEPHONE"}}] =
               edus_for("remote.test")
    end
  end

  describe "keys" do
    test "ours are given to a server that asks", %{remote: remote} do
      keys = upload!(@alice)

      assert {200, _} =
               Keys.upload(@alice, %{
                 "one_time_keys" => %{"signed_curve25519:AAAA" => %{"key" => "k1"}}
               })

      conn =
        FakeServer.call(remote, "POST", "/_matrix/federation/v1/user/keys/query", %{
          "device_keys" => %{@alice_id => [], "@bob:sukhi.social" => [], @mallory => []}
        })

      assert %{"device_keys" => devices} = FakeServer.json(conn)
      assert devices == %{@alice_id => %{"ALICEPHONE" => keys}, "@bob:sukhi.social" => %{}}

      conn =
        FakeServer.call(remote, "POST", "/_matrix/federation/v1/user/keys/claim", %{
          "one_time_keys" => %{@alice_id => %{"ALICEPHONE" => "signed_curve25519"}}
        })

      assert %{"one_time_keys" => %{@alice_id => %{"ALICEPHONE" => claimed}}} =
               FakeServer.json(conn)

      assert Map.keys(claimed) == ["signed_curve25519:AAAA"]
    end

    test "a user's query reaches the server of a remote user", %{remote: remote} do
      theirs = device_keys(@mallory, "MALLORYPHONE")
      stranger = device_keys("@x:other.test", "D")

      FakeServer.set_handler(remote, fn
        %{uri: "/_matrix/federation/v1/user/keys/query", body: body} ->
          assert body == %{"device_keys" => %{@mallory => []}}

          {200,
           %{
             "device_keys" => %{
               @mallory => %{
                 "MALLORYPHONE" => theirs,
                 "OTHER" => %{"user_id" => "@else:remote.test", "device_id" => "OTHER"}
               },
               "@x:other.test" => %{"D" => stranger}
             }
           }}

        %{uri: "/_matrix/federation/v1/user/keys/claim"} ->
          {200,
           %{
             "one_time_keys" => %{
               @mallory => %{"MALLORYPHONE" => %{"signed_curve25519:Z" => %{"key" => "kz"}}},
               "@x:other.test" => %{"D" => %{"a:b" => %{}}}
             }
           }}
      end)

      assert {200, body} = Keys.query(@alice, %{"device_keys" => %{@mallory => []}})
      assert body["device_keys"] == %{@mallory => %{"MALLORYPHONE" => theirs}}
      assert body["failures"] == %{}

      assert {200, body} =
               Keys.claim(@alice, %{
                 "one_time_keys" => %{@mallory => %{"MALLORYPHONE" => "signed_curve25519"}}
               })

      assert body["one_time_keys"] == %{
               @mallory => %{"MALLORYPHONE" => %{"signed_curve25519:Z" => %{"key" => "kz"}}}
             }
    end

    test "a server that cannot be asked is a failure, not an error" do
      FakeServer.start("down.test", fn _ -> {500, %{}} end)
      silent = "@u:nowhere.test"

      assert {200, body} =
               Keys.query(@alice, %{"device_keys" => %{"@u:down.test" => [], silent => []}})

      assert %{"down.test" => %{"errcode" => _}, "nowhere.test" => %{"errcode" => _}} =
               body["failures"]
    end
  end
end
