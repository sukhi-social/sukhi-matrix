# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.LimitsTest do
  # What one user may make the server keep.
  use SukhiMatrix.DataCase, async: false

  alias SukhiMatrix.{Client, Media, ServerKeys}
  alias SukhiMatrix.Auth
  alias SukhiMatrix.Client.{AccountData, Directory, Ephemeral, Keys}

  @alice %Auth{user_id: "@alice:sukhi.social", device_id: "A", sub: "sub"}
  @bob %Auth{user_id: "@bob:sukhi.social", device_id: "B", sub: "sub"}

  setup do
    :persistent_term.put({ServerKeys, :keys}, %{current: ServerKeys.new_key(), old: []})

    on_exit(fn ->
      ServerKeys.forget()
      Application.delete_env(:sukhi_matrix, :limits)
    end)
  end

  defp limit(limits), do: Application.put_env(:sukhi_matrix, :limits, limits)

  defp room! do
    {200, %{"room_id" => room_id}} = Client.create_room(@alice, %{})
    room_id
  end

  defp send_text(room_id, txn, text),
    do: Client.send_event(@alice, room_id, "m.room.message", txn, %{"body" => text})

  test "an event over 64 KiB, or with too long a type or state key, is refused" do
    room_id = room!()
    big = String.duplicate("a", 70_000)
    long = String.duplicate("a", 256)

    assert {413, %{"errcode" => "M_TOO_LARGE"}} = send_text(room_id, "1", big)
    assert {413, _} = Client.put_state(@alice, room_id, long, "", %{})
    assert {413, _} = Client.put_state(@alice, room_id, "x.y", long, %{})
    assert {413, _} = Client.create_room(@alice, %{"name" => big})
    assert {200, _} = send_text(room_id, "2", String.duplicate("a", 60_000))
  end

  test "rooms, invites and aliases have a limit" do
    limit(rooms_per_user: 1, invites_per_room: 1, aliases_per_room: 1)
    invites = [@bob.user_id, "@carol:sukhi.social"]

    assert {400, %{"errcode" => "M_INVALID_PARAM"}} =
             Client.create_room(@alice, %{"invite" => invites})

    room_id = room!()

    assert {400, %{"errcode" => "M_RESOURCE_LIMIT_EXCEEDED"}} = Client.create_room(@alice, %{})

    body = %{"room_id" => room_id}
    assert {200, _} = Directory.put_alias(@alice, "#one:sukhi.social", body)
    assert {400, _} = Directory.put_alias(@alice, "#two:sukhi.social", body)
  end

  test "uploads at once cannot each pass the file limit" do
    limit(media_bytes_per_user: 10)

    results =
      1..6
      |> Task.async_stream(
        fn _ -> Media.store(@alice.user_id, "123456", "text/plain", nil) end,
        ordered: false
      )
      |> Enum.map(fn {:ok, r} -> r end)

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
  end

  test "files, account data and push rules have a limit" do
    limit(media_bytes_per_user: 10, account_data_per_user: 1, push_rules_bytes: 10)

    assert {:ok, _} = Media.store(@alice.user_id, "123456", "text/plain", nil)
    assert {:error, :quota} = Media.store(@alice.user_id, "123456", "text/plain", nil)

    put = fn type -> AccountData.put(@alice, @alice.user_id, type, %{"a" => 1}) end
    assert {200, _} = put.("com.example.one")
    assert {200, _} = put.("com.example.one")
    assert {400, %{"errcode" => "M_RESOURCE_LIMIT_EXCEEDED"}} = put.("com.example.two")

    rule = %{"actions" => ["notify"], "pattern" => "cake"}

    assert {413, _} = AccountData.put_rule(@alice, "global", "content", "cake", rule, %{})
  end

  test "a receipt's thread is an event of the room" do
    room_id = room!()
    {200, %{"event_id" => said}} = send_text(room_id, "1", "hi")

    receipt = fn thread ->
      Ephemeral.receipt(@alice, room_id, "m.read", said, %{"thread_id" => thread})
    end

    assert {404, _} = receipt.("$made-up")
    assert {200, _} = receipt.(said)
  end

  test "a device's keys and the messages waiting for it have a limit" do
    limit(one_time_keys_per_device: 1, to_device_per_pair: 2, to_device_bytes: 100)
    one = fn id -> %{"one_time_keys" => %{("signed_curve25519:" <> id) => "k"}} end

    assert {200, _} = Keys.upload(@bob, one.("1"))
    assert {400, %{"errcode" => "M_RESOURCE_LIMIT_EXCEEDED"}} = Keys.upload(@bob, one.("2"))

    limit(to_device_per_pair: 2, to_device_bytes: 100, fallback_algorithms_per_device: 1)

    fallback = fn algorithm -> %{"fallback_keys" => %{(algorithm <> ":1") => "k"}} end
    assert {200, _} = Keys.upload(@bob, fallback.("one"))
    assert {400, _} = Keys.upload(@bob, fallback.("two"))

    # bob's device is known once it has keys of its own
    :ok =
      SukhiMatrix.Store.Keys.put_device_keys(@bob.user_id, @bob.device_id, %{"keys" => %{}})

    send_to = fn txn, content ->
      body = %{"messages" => %{@bob.user_id => %{@bob.device_id => content}}}
      Keys.send_to_device(@alice, "m.dummy", txn, body)
    end

    for n <- 1..3, do: assert({200, _} = send_to.("#{n}", %{"n" => n}))

    waiting = SukhiMatrix.Store.Keys.to_device(@bob.user_id, @bob.device_id)
    assert Enum.map(waiting, & &1.content["n"]) == [2, 3]

    assert {413, _} = send_to.("4", %{"n" => String.duplicate("a", 200)})
  end
end
