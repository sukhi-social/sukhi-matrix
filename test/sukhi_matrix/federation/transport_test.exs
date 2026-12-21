# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Federation.TransportTest do
  # The HTTPS transport, with Req.Test in place of the network.
  use ExUnit.Case, async: false

  alias SukhiMatrix.Federation.Transport.Http

  setup do
    Req.Test.stub(SukhiMatrix.Federation, fn conn -> Plug.Conn.send_resp(conn, 404, "") end)
    :ok
  end

  describe "where a server is" do
    test "a name with a port, an IP, and an IPv6 address are used as they are" do
      assert {:ok, "https://example.org:9000"} = Http.base_url("example.org:9000")
      assert {:ok, "https://192.0.2.7:8448"} = Http.base_url("192.0.2.7")
      assert {:ok, "https://[2001:db8::1]:8448"} = Http.base_url("[2001:db8::1]")
      assert {:ok, "https://[2001:db8::1]:1234"} = Http.base_url("[2001:db8::1]:1234")
      assert {:error, :bad_server_name} = Http.base_url("example.org:notaport")
      assert {:error, :bad_server_name} = Http.base_url("")
    end

    test "a name alone is looked up in .well-known, and 8448 is the last resort" do
      Req.Test.stub(SukhiMatrix.Federation, fn
        %{request_path: "/.well-known/matrix/server", host: "delegating.test"} = conn ->
          Req.Test.json(conn, %{"m.server" => "matrix.delegating.test:443"})

        %{request_path: "/.well-known/matrix/server", host: "portless.test"} = conn ->
          Req.Test.json(conn, %{"m.server" => "matrix.portless.test"})

        conn ->
          Plug.Conn.send_resp(conn, 404, "")
      end)

      assert {:ok, "https://matrix.delegating.test:443"} = Http.base_url("delegating.test")
      assert {:ok, "https://matrix.portless.test:8448"} = Http.base_url("portless.test")
      assert {:ok, "https://plain.test:8448"} = Http.base_url("plain.test")
    end
  end

  test "a request goes signed, with its body, and the answer is read" do
    test = self()

    Req.Test.stub(SukhiMatrix.Federation, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      send(
        test,
        {:got, conn.method, conn.request_path, conn.query_string,
         Plug.Conn.get_req_header(conn, "authorization"), body, conn.host, conn.port}
      )

      Req.Test.json(conn, %{"ok" => true})
    end)

    request = %{
      method: "PUT",
      uri: "/_matrix/federation/v1/send/t1?a=b",
      headers: [{"authorization", "X-Matrix origin=\"a\""}],
      body: %{"x" => 1},
      origin: "a",
      destination: "192.0.2.7:8448"
    }

    assert {:ok, %{status: 200, body: %{"ok" => true}}} = Http.deliver(request)

    assert_received {:got, "PUT", "/_matrix/federation/v1/send/t1", "a=b",
                     ["X-Matrix origin=\"a\""], body, "192.0.2.7", 8448}

    assert JSON.decode!(body) == %{"x" => 1}
  end

  test "an answer that is not JSON is empty, not a crash" do
    Req.Test.stub(SukhiMatrix.Federation, fn conn -> Plug.Conn.send_resp(conn, 502, "<html>") end)

    assert {:ok, %{status: 502, body: %{}}} =
             Http.deliver(%{
               method: "GET",
               uri: "/x",
               headers: [],
               body: :none,
               origin: "a",
               destination: "192.0.2.7"
             })
  end

  test "an answer past the limit is empty, and is not read to its end" do
    Req.Test.stub(SukhiMatrix.Federation, fn conn ->
      Plug.Conn.send_resp(conn, 200, String.duplicate("a", 51 * 1024 * 1024))
    end)

    assert {:ok, %{status: 200, body: %{}}} =
             Http.deliver(%{
               method: "GET",
               uri: "/x",
               headers: [],
               body: :none,
               origin: "a",
               destination: "192.0.2.7"
             })
  end

  describe "our own network" do
    setup do
      Application.put_env(:sukhi_matrix, :federation_allow_private, false)
      on_exit(fn -> Application.put_env(:sukhi_matrix, :federation_allow_private, true) end)
    end

    test "is not reached by a name someone else chose" do
      for destination <- [
            "127.0.0.1",
            "10.1.2.3:8448",
            "192.168.0.9",
            "172.16.0.1",
            "169.254.169.254",
            "[::1]:8448",
            "[fd00::1]",
            "[fe80::1]",
            "[::ffff:10.0.0.1]",
            "0.0.0.0"
          ] do
        request = %{
          method: "GET",
          uri: "/x",
          headers: [],
          body: :none,
          origin: "a",
          destination: destination
        }

        assert {:error, :private_address} = Http.deliver(request), destination
      end
    end

    test "and a public address is" do
      refute Http.private?({192, 0, 2, 7})
      refute Http.private?({8, 8, 8, 8})
      refute Http.private?({172, 32, 0, 1})
      refute Http.private?({0x2001, 0xDB8, 0, 0, 0, 0, 0, 1})
    end

    test "nor by an address that stands for one" do
      for ip <- [
            {198, 18, 0, 1},
            {192, 0, 0, 8},
            {224, 0, 0, 1},
            {255, 255, 255, 255},
            {0xFF02, 0, 0, 0, 0, 0, 0, 1},
            # 6to4 and NAT64 of 10.0.0.1
            {0x2002, 0x0A00, 0x0001, 0, 0, 0, 0, 1},
            {0x64, 0xFF9B, 0, 0, 0, 0, 0x0A00, 0x0001}
          ] do
        assert Http.private?(ip), inspect(ip)
      end

      refute Http.private?({0x2002, 0x0808, 0x0808, 0, 0, 0, 0, 1})
    end
  end
end
