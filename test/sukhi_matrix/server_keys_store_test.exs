# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.ServerKeysStoreTest do
  @moduledoc """
  `SukhiMatrix.ServerKeys` against the real table: the first use makes one
  current key, every later use signs with that one, and a retired key stays
  listed.
  """

  use SukhiMatrix.DataCase, async: false

  alias Polyjuice.Util.Ed25519.VerifyKey
  alias SukhiMatrix.Repo
  alias SukhiMatrix.ServerKeys
  alias SukhiMatrix.Schema.ServerKey

  setup do
    ServerKeys.forget()
    on_exit(&ServerKeys.forget/0)
  end

  defp current_rows, do: Repo.all(ServerKey)

  defp verify_key(%{"verify_keys" => keys}) do
    [{"ed25519:" <> version, %{"key" => key}}] = Map.to_list(keys)
    VerifyKey.from_base64(key, version)
  end

  test "the first use makes one key, and later uses sign with it" do
    doc = ServerKeys.document()

    assert [%ServerKey{slot: "current", key_id: key_id}] = current_rows()
    assert Map.keys(doc["verify_keys"]) == [key_id]
    assert Polyjuice.Util.JSON.signed?(doc, "sukhi.social", verify_key(doc))

    # Read back from the table, not only from this node's cache.
    ServerKeys.forget()
    assert Map.keys(ServerKeys.document()["verify_keys"]) == [key_id]
    assert length(current_rows()) == 1
  end

  test "nodes racing to make the first key end with one" do
    ids =
      1..8
      |> Task.async_stream(
        fn _ ->
          ServerKeys.forget()
          ServerKeys.signing_key() |> Polyjuice.Util.SigningKey.id()
        end,
        max_concurrency: 8
      )
      |> Enum.map(fn {:ok, id} -> id end)
      |> Enum.uniq()

    assert [%ServerKey{key_id: key_id}] = current_rows()
    assert ids == [key_id]
  end

  test "a retired key is listed as old, and the current one still signs" do
    retired = %{ServerKeys.new_key() | expired_at: ~U[2026-12-01 00:00:00.000000Z]}
    {:ok, retired} = Repo.insert(retired)

    doc = ServerKeys.document()

    assert %{"key" => key, "expired_ts" => ts} = doc["old_verify_keys"][retired.key_id]
    assert key == retired.public_key
    assert ts == DateTime.to_unix(retired.expired_at, :millisecond)
    refute Map.has_key?(doc["verify_keys"], retired.key_id)
    assert Polyjuice.Util.JSON.signed?(doc, "sukhi.social", verify_key(doc))
  end
end
