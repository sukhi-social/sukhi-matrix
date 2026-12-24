# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.StoreTablesTest do
  # What the Postgres tables have to keep for the stores beside the rooms.
  use SukhiMatrix.DataCase, async: false

  alias SukhiMatrix.Store
  alias SukhiMatrix.Store.{Approvals, Devices, Directory, Keys, Receipts}

  @alice "@alice:sukhi.social"
  @room "!r:sukhi.social"

  test "a one-time key is given out once, then the fallback key again and again" do
    :ok = Keys.add_one_time_keys(@alice, "D", [{"alg:1", "alg", "k1"}, {"alg:2", "alg", "k2"}])
    :ok = Keys.put_fallback_key(@alice, "D", "alg", "alg:f", "kf")

    assert Keys.claim(@alice, "D", "alg") == {"alg:1", "k1"}
    assert Keys.claim(@alice, "D", "alg") == {"alg:2", "k2"}
    assert Keys.unused_fallback_types(@alice, "D") == ["alg"]
    assert Keys.claim(@alice, "D", "alg") == {"alg:f", "kf"}
    assert Keys.claim(@alice, "D", "alg") == {"alg:f", "kf"}
    assert Keys.unused_fallback_types(@alice, "D") == []
  end

  test "a batch with one refused write keeps none of it" do
    :ok = Keys.add_one_time_keys(@alice, "D", [{"alg:1", "alg", "k1"}])

    assert {:error, _} =
             Keys.add_one_time_keys(@alice, "D", [{"alg:2", "alg", "k2"}, {"alg:1", "alg", "x"}])

    assert Keys.one_time_key_counts(@alice, "D") == %{"alg" => 1}
  end

  test "account data replaces itself, and a NUL in it is kept" do
    :ok = Store.put_account_data(@alice, "", "m.direct", %{"a" => 1})
    %{stream: first} = Store.account_data(@alice, "", "m.direct")
    :ok = Store.put_account_data(@alice, "", "m.direct", %{"a" => <<"x", 0>>})

    assert [%{content: %{"a" => <<"x", 0>>}, stream: second}] = Store.account_data(@alice)
    assert second > first
  end

  test "a receipt only moves forward" do
    [one, two, three] = for _ <- 1..3, do: Ecto.UUID.generate(version: 7, precision: :monotonic)

    assert Receipts.put(@room, @alice, "m.read", "", "$2", two, 1) == :ok
    assert Receipts.put(@room, @alice, "m.read", "", "$1", one, 2) == :old
    assert Receipts.put(@room, @alice, "m.read", "", "$3", three, 3) == :ok
    assert [%{event_id: "$3"}] = Receipts.receipts([@room], nil)
  end

  test "an alias is taken once; listing twice is listing once" do
    assert Directory.put_alias("#tea:sukhi.social", @room, @alice) == :ok
    assert Directory.put_alias("#tea:sukhi.social", @room, @alice) == {:error, :taken}
    assert Directory.set_public(@room, true) == :ok
    assert Directory.set_public(@room, true) == :ok
    assert Directory.public_rooms() == [@room]
  end

  test "a device name is replaced, and an approval is used once" do
    :ok = Devices.put_name(@alice, "D", "phone")
    :ok = Devices.put_name(@alice, "D", "laptop")
    assert Devices.names([@alice]) == %{{@alice, "D"} => "laptop"}

    :ok = Approvals.put(@alice, 100)
    assert Approvals.take(@alice, 50) == :ok
    assert Approvals.take(@alice, 50) == :none
  end
end
