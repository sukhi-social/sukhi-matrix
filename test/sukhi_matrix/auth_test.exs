# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.AuthTest do
  # sukhi is played by Req.Test.
  use SukhiMatrix.DataCase, async: false

  import Plug.Test

  alias SukhiMatrix.Auth
  alias SukhiMatrix.Auth.Issuer

  @issuer "https://sukhi.social/"
  @claims %{
    "active" => true,
    "sub" => "u1",
    "username" => "alice",
    "scope" => "urn:matrix:client:api:* urn:matrix:client:device:ABC"
  }

  setup do
    Issuer.forget()
    on_exit(&Issuer.forget/0)
  end

  defp sukhi(claims, discovery \\ %{}) do
    Req.Test.stub(Auth, fn
      %{request_path: "/.well-known/oauth-authorization-server"} = conn ->
        Req.Test.json(
          conn,
          Map.merge(
            %{"issuer" => @issuer, "introspection_endpoint" => @issuer <> "oauth/introspect"},
            discovery
          )
        )

      %{request_path: "/oauth/introspect"} = conn ->
        assert ["Basic " <> _] = Plug.Conn.get_req_header(conn, "authorization")
        Req.Test.json(conn, claims)
    end)
  end

  defp call(token \\ "t") do
    conn(:get, "/")
    |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)
    |> Auth.authenticate()
  end

  test "a Matrix token is its user and device" do
    sukhi(@claims)
    assert {:ok, %{user_id: "@alice:sukhi.social", device_id: "ABC", sub: "u1"}} = call()
    assert {:ok, _} = call()
  end

  test "an answer is kept for a while: a burst is one question to sukhi" do
    Application.put_env(:sukhi_matrix, :introspection_ttl_ms, 60_000)
    Issuer.forget_tokens()

    on_exit(fn ->
      Application.put_env(:sukhi_matrix, :introspection_ttl_ms, 0)
      Issuer.forget_tokens()
    end)

    me = self()

    Req.Test.stub(Auth, fn
      %{request_path: "/.well-known/oauth-authorization-server"} = conn ->
        Req.Test.json(conn, %{
          "issuer" => @issuer,
          "introspection_endpoint" => @issuer <> "oauth/introspect"
        })

      %{request_path: "/oauth/introspect"} = conn ->
        send(me, :asked)
        Req.Test.json(conn, @claims)
    end)

    assert {:ok, _} = call("kept")
    assert {:ok, _} = call("kept")
    assert {:ok, _} = call("kept")
    assert_received :asked
    refute_received :asked

    # a device signed out: nothing is believed from before
    Issuer.forget_tokens()
    assert {:ok, _} = call("kept")
    assert_received :asked
  end

  test "no token, and an inactive one" do
    assert {:error, 401, %{"errcode" => "M_MISSING_TOKEN"}} = Auth.authenticate(conn(:get, "/"))

    sukhi(%{"active" => false})
    assert {:error, 401, %{"errcode" => "M_UNKNOWN_TOKEN", "soft_logout" => true}} = call()
  end

  test "a token for something else, or for two devices, is refused" do
    for scope <- [
          "read write",
          "urn:matrix:client:device:ABC",
          "urn:matrix:client:api:*",
          "urn:matrix:client:api:* urn:matrix:client:device:A urn:matrix:client:device:B"
        ] do
      sukhi(%{@claims | "scope" => scope})
      assert {:error, 403, _} = call(), scope
    end
  end

  test "a localpart stays with the account that used it first" do
    sukhi(@claims)
    assert {:ok, _} = call()

    sukhi(%{@claims | "sub" => "u2"})
    assert {:error, 403, _} = call()

    sukhi(%{@claims | "username" => "alice2"})
    assert {:error, 403, _} = call()
  end

  test "when sukhi cannot be asked it is 503, not a sign-out" do
    Req.Test.stub(Auth, &Req.Test.transport_error(&1, :econnrefused))

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, 503, _} = call()
    end)
  end

  test "a discovery document that is not the issuer's is not believed" do
    for discovery <- [
          %{"issuer" => "https://evil.example/"},
          %{"introspection_endpoint" => "https://evil.example/introspect"}
        ] do
      Issuer.forget()
      sukhi(@claims, discovery)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, 503, _} = call()
      end)
    end
  end
end
