# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Federation.AuthTest do
  use SukhiMatrix.DataCase, async: false

  alias Polyjuice.Util.{Ed25519, JSON}
  alias SukhiMatrix.FakeServer
  alias SukhiMatrix.Federation.{RemoteKeys, Transport.Loopback, XMatrix}
  alias SukhiMatrix.Store.Directory

  @alias_path "/_matrix/federation/v1/query/directory?room_alias=%23x%3Asukhi.social"

  setup do
    Loopback.reset()
    on_exit(&Loopback.reset/0)
    {:ok, remote: FakeServer.start("remote.test")}
  end

  describe "the spec's signing vectors" do
    # Matrix spec, "Signing JSON": examples with this key
    @seed "YJDBA9Xnr2sVqXD9Vj7XVUnmFZcZrlw8Md7kMW+3XA1"
    test "an empty object and a small one sign as the spec says" do
      key = Ed25519.SigningKey.from_base64(@seed, "1")

      assert {:ok, %{"signatures" => %{"domain" => %{"ed25519:1" => sig}}}} =
               JSON.sign(%{}, "domain", key)

      assert sig ==
               "K8280/U9SSy9IVtjBuVeLr+HpOB4BQFWbg+UZaADMtTdGYI7Geitb76LTrr5QV/7Xg4ahLwYGYZzuHGZKM5ZAQ"

      assert {:ok, %{"signatures" => %{"domain" => %{"ed25519:1" => sig}}}} =
               JSON.sign(%{"one" => 1, "two" => "Two"}, "domain", key)

      assert sig ==
               "KqmLSbO39/Bzb0QIYE82zqLwsA+PDzYIpIRA2sRQ4sL53+sN6/fpNSoqE7BP7vBZhG6kYdD13EIMJpvhJI+6Bw"
    end
  end

  describe "the X-Matrix header" do
    test "is read with quotes, any case, any order, and unknown parameters" do
      header =
        ~s(x-matrix SIG="abc",key="ed25519:k1",extra="1",origin=a.example,destination="b.example")

      assert {:ok,
              %{origin: "a.example", destination: "b.example", key: "ed25519:k1", sig: "abc"}} =
               XMatrix.parse(header)

      assert {:ok, %{destination: nil}} =
               XMatrix.parse(~s(X-Matrix origin="a",key="ed25519:1",sig="s"))

      assert :error = XMatrix.parse("Bearer abc")
      assert :error = XMatrix.parse(~s(X-Matrix origin="a"))
      assert :error = XMatrix.parse(nil)
    end

    test "what is signed is the method, uri, names and content, and no other part" do
      key = Ed25519.SigningKey.from_base64(@seed, "1")

      public =
        Base.encode64(
          elem(:crypto.generate_key(:eddsa, :ed25519, Base.decode64!(@seed <> "=")), 0),
          padding: false
        )

      header = XMatrix.sign("PUT", "/_matrix/federation/v1/send/1", "a", "b", %{"x" => 1}, key)
      {:ok, p} = XMatrix.parse(header)

      assert XMatrix.verify?(p, "PUT", "/_matrix/federation/v1/send/1", %{"x" => 1}, public)
      refute XMatrix.verify?(p, "PUT", "/_matrix/federation/v1/send/2", %{"x" => 1}, public)
      refute XMatrix.verify?(p, "POST", "/_matrix/federation/v1/send/1", %{"x" => 1}, public)
      refute XMatrix.verify?(p, "PUT", "/_matrix/federation/v1/send/1", %{"x" => 2}, public)

      refute XMatrix.verify?(
               %{p | destination: "c"},
               "PUT",
               "/_matrix/federation/v1/send/1",
               %{"x" => 1},
               public
             )
    end
  end

  describe "a request from another server" do
    test "signed with its key, it is let in; its key is fetched once", %{remote: remote} do
      for _ <- 1..2 do
        conn = FakeServer.call(remote, "GET", @alias_path)
        assert conn.status == 404
        assert %{"errcode" => "M_NOT_FOUND"} = FakeServer.json(conn)
      end

      assert FakeServer.key_hits(remote) == 1
    end

    test "a request signed by another key, for another path, or for another server is 401",
         %{remote: remote} do
      {_, seed} = :crypto.generate_key(:eddsa, :ed25519)
      version = String.replace_prefix(remote.key_id, "ed25519:", "")
      forged = Ed25519.SigningKey.from_base64(Base.encode64(seed, padding: false), version)

      for opts <- [
            [key: forged],
            [
              signed_path: "/_matrix/federation/v1/query/directory?room_alias=%23y%3Asukhi.social"
            ],
            [destination: "other.example"],
            [authorization: "Bearer nope"],
            [authorization: ~s(X-Matrix origin="remote.test",key="ed25519:unknown",sig="AAAA")]
          ] do
        conn = FakeServer.call(remote, "GET", @alias_path, :none, opts)
        assert conn.status == 401, inspect(opts)
        assert %{"errcode" => "M_UNAUTHORIZED"} = FakeServer.json(conn)
      end
    end

    test "a server cannot call as us", %{remote: remote} do
      assert FakeServer.call(remote, "GET", @alias_path, :none, origin: "sukhi.social").status ==
               401
    end

    test "a request without destination (servers before 1.3) is taken as ours", %{remote: remote} do
      {:ok, signed} =
        JSON.sign(
          XMatrix.object("GET", @alias_path, remote.name, nil, :none),
          remote.name,
          remote.key
        )

      sig = signed["signatures"][remote.name][remote.key_id]

      auth = ~s(X-Matrix origin="#{remote.name}",key="#{remote.key_id}",sig="#{sig}")
      assert FakeServer.call(remote, "GET", @alias_path, :none, authorization: auth).status == 404
    end

    test "an alias of ours is answered, one of someone else's is not", %{remote: remote} do
      :ok = Directory.put_alias("#x:sukhi.social", "!r:sukhi.social", "@a:sukhi.social")

      conn = FakeServer.call(remote, "GET", @alias_path)

      assert %{"room_id" => "!r:sukhi.social", "servers" => ["sukhi.social"]} =
               FakeServer.json(conn)

      other = "/_matrix/federation/v1/query/directory?room_alias=%23x%3Aelsewhere.test"
      assert FakeServer.call(remote, "GET", other).status == 404
    end
  end

  describe "key documents" do
    test "one that names another server or is signed by no key of its own is refused", %{
      remote: remote
    } do
      doc = FakeServer.key_document(remote)

      assert {:ok, _} = RemoteKeys.check(doc, "remote.test", 0)
      assert {:error, :bad_key_document} = RemoteKeys.check(doc, "other.test", 0)

      assert {:error, :bad_signature} =
               RemoteKeys.check(%{doc | "signatures" => %{}}, "remote.test", 0)

      other = FakeServer.start("remote.test")
      forged = %{doc | "signatures" => FakeServer.key_document(other)["signatures"]}
      assert {:error, :bad_signature} = RemoteKeys.check(forged, "remote.test", 0)
    end

    test "valid_until_ts is cut to a week" do
      remote = FakeServer.start("far.test")
      doc = FakeServer.key_document(remote, valid_until_ts: 10_000_000_000_000)
      assert {:ok, %{"valid_until_ts" => until}} = RemoteKeys.check(doc, "far.test", 1_000)
      assert until == 1_000 + 7 * 86_400_000
    end

    test "an expired document is fetched again; one that cannot be is refused", %{remote: remote} do
      past = System.system_time(:millisecond) - 1000
      FakeServer.set_handler(remote, fn _ -> {404, %{}} end)

      Loopback.register(remote.name, fn request ->
        send(self(), {:ignored, request})
        {200, FakeServer.key_document(remote, valid_until_ts: past)}
      end)

      assert {:error, :key_expired} = RemoteKeys.get("sukhi.social", remote.name, remote.key_id)

      # the server is back with a good document
      remote = %{remote | pid: remote.pid}
      Loopback.register(remote.name, fn _ -> {200, FakeServer.key_document(remote)} end)
      Process.sleep(1)
      assert {:ok, public} = RemoteKeys.get("sukhi.social", remote.name, remote.key_id)
      assert public == remote.public
    end

    test "an old key checks an event of its time, and nothing today", %{remote: remote} do
      old = %{"ed25519:old" => %{"key" => remote.public, "expired_ts" => 5_000}}
      Loopback.register(remote.name, fn _ -> {200, FakeServer.key_document(remote, old: old)} end)

      assert {:ok, _} = RemoteKeys.get("sukhi.social", remote.name, "ed25519:old", 4_000)

      assert {:error, :unknown_key} =
               RemoteKeys.get("sukhi.social", remote.name, "ed25519:old", 6_000)

      assert {:error, :unknown_key} =
               RemoteKeys.get("sukhi.social", remote.name, "ed25519:old", :now)
    end
  end
end
