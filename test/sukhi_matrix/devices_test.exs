# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.DevicesTest do
  # A user's devices, which are their sign-ins at sukhi, and what sukhi's
  # settings page asks of this server. sukhi is played by Req.Test.
  use SukhiMatrix.DataCase, async: false

  import Plug.Test

  alias SukhiMatrix.{AccountManagement, Accounts, Auth}
  alias SukhiMatrix.Auth.Issuer
  alias SukhiMatrix.Store.Devices, as: DeviceStore

  @alice "@alice:sukhi.social"
  @devices "/_matrix/client/v3/devices"

  setup do
    Issuer.forget()
    on_exit(&Issuer.forget/0)

    sukhi([
      %{"device_id" => "PHONE", "display_name" => "Element X", "last_seen_ts" => 1_700_000_000},
      %{"device_id" => "LAPTOP", "display_name" => "Element", "last_seen_ts" => nil}
    ])
  end

  # sukhi, where alice is signed in on these devices
  defp sukhi(devices) do
    issuer = "https://sukhi.social/"

    Req.Test.stub(Auth, fn
      %{request_path: "/.well-known/oauth-authorization-server"} = conn ->
        Req.Test.json(conn, %{
          "issuer" => issuer,
          "introspection_endpoint" => issuer <> "oauth/introspect"
        })

      %{request_path: "/oauth/introspect"} = conn ->
        Req.Test.json(conn, %{
          "active" => true,
          "sub" => "u1",
          "username" => "alice",
          "scope" => "urn:matrix:client:api:* urn:matrix:client:device:PHONE"
        })

      %{request_path: "/oauth/resource/users/alice/devices"} = conn ->
        assert ["Basic " <> _] = Plug.Conn.get_req_header(conn, "authorization")

        if devices,
          do: Req.Test.json(conn, %{"username" => "alice", "devices" => devices}),
          else: Plug.Conn.send_resp(conn, 503, "")
    end)
  end

  defp call(method, path, body \\ nil), do: request(method, path, body, "Bearer t")

  defp as_sukhi(method, path, body \\ nil) do
    basic = Plug.BasicAuth.encode_basic_auth("sukhi-matrix", "dev-secret")
    request(method, path, body, basic)
  end

  defp request(method, path, body, authorization) do
    conn = if body, do: conn(method, path, JSON.encode!(body)), else: conn(method, path)

    conn =
      conn
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("authorization", authorization)
      |> SukhiMatrix.Web.call([])

    {conn.status, JSON.decode!(conn.resp_body)}
  end

  describe "/devices" do
    test "the user's sign-ins, by their app's name until the user names them" do
      assert {200, %{"devices" => [phone, laptop]}} = call(:get, @devices)

      assert phone == %{
               "device_id" => "PHONE",
               "display_name" => "Element X",
               "last_seen_ts" => 1_700_000_000
             }

      assert laptop == %{"device_id" => "LAPTOP", "display_name" => "Element"}

      assert {200, %{}} = call(:put, @devices <> "/LAPTOP", %{"display_name" => "My laptop"})
      assert {200, %{"display_name" => "My laptop"}} = call(:get, @devices <> "/LAPTOP")
      assert {200, %{"display_name" => "Element X"}} = call(:get, @devices <> "/PHONE")
      # nothing asked, nothing changed
      assert {200, %{}} = call(:put, @devices <> "/LAPTOP", %{})
      assert {200, %{"display_name" => "My laptop"}} = call(:get, @devices <> "/LAPTOP")
    end

    test "a device that is not the user's is not there; a name must be one" do
      # named here, but not signed in
      :ok = DeviceStore.put_name(@alice, "OLD", "Old")
      assert {404, %{"errcode" => "M_NOT_FOUND"}} = call(:get, @devices <> "/OLD")

      assert {404, %{"errcode" => "M_NOT_FOUND"}} =
               call(:put, @devices <> "/OLD", %{"display_name" => "x"})

      for name <- ["", 5, String.duplicate("a", 101)] do
        assert {400, %{"errcode" => "M_INVALID_PARAM"}} =
                 call(:put, @devices <> "/PHONE", %{"display_name" => name})
      end
    end

    test "signing out is done in sukhi's settings; once the device is gone, fine" do
      assert {401, %{"flows" => flows, "params" => params, "session" => session}} =
               call(:delete, @devices <> "/LAPTOP")

      assert %{"stages" => ["m.oauth"]} in flows
      assert is_binary(session) and session != ""

      assert params["m.oauth"]["url"] ==
               "https://sukhi.social/settings/matrix?action=org.matrix.device_delete&device_id=LAPTOP"

      many = "/_matrix/client/v3/delete_devices"
      assert {401, %{"params" => params}} = call(:post, many, %{"devices" => ["GONE", "LAPTOP"]})

      assert params["m.oauth"]["url"] ==
               "https://sukhi.social/settings/matrix?action=org.matrix.devices_list"

      assert {200, %{}} = call(:delete, @devices <> "/GONE")
      assert {200, %{}} = call(:post, many, %{"devices" => ["GONE"]})

      for ids <- ["LAPTOP", [5], nil] do
        assert {400, %{"errcode" => "M_BAD_JSON"}} = call(:post, many, %{"devices" => ids})
      end
    end

    @tag :capture_log
    test "sukhi that cannot be asked is not an empty list" do
      sukhi(nil)
      assert {503, _} = call(:get, @devices)
      assert {503, _} = call(:get, @devices <> "/PHONE")
      assert {503, _} = call(:delete, @devices <> "/PHONE")
    end

    test "an application service's user has the service's device, and keeps it" do
      who = %Auth{
        user_id: "@loka:sukhi.social",
        device_id: "appservice",
        sub: "loka",
        appservice: "loka"
      }

      assert {200, %{"devices" => [%{"device_id" => "appservice"}]}} =
               SukhiMatrix.Client.Devices.list(who)

      assert {403, _} = SukhiMatrix.Client.Devices.delete(who, "appservice")
    end
  end

  describe "what sukhi's settings page asks" do
    @account "/_sukhi/v1/users/alice"

    test "the names and the approval, for the account that holds the name" do
      :ok = DeviceStore.put_name(@alice, "PHONE", "My phone")

      # not signed in to Matrix yet: an ID, and nothing to approve
      assert {200, %{"user_id" => @alice, "device_names" => names, "reset_until" => nil}} =
               as_sukhi(:get, @account <> "?sub=u1")

      assert names == %{}
      assert {404, _} = as_sukhi(:post, @account <> "/cross_signing_reset", %{"sub" => "u1"})
      assert AccountManagement.reset_until(@alice) == nil

      :ok = Accounts.bind("u1", "alice")

      assert {200, %{"device_names" => %{"PHONE" => "My phone"}, "reset_until" => nil}} =
               as_sukhi(:get, @account <> "?sub=u1")

      assert {200, %{"reset_until" => until}} =
               as_sukhi(:post, @account <> "/cross_signing_reset", %{"sub" => "u1"})

      assert until > System.system_time(:millisecond)
      assert {200, %{"reset_until" => ^until}} = as_sukhi(:get, @account <> "?sub=u1")
      assert :ok = AccountManagement.take_reset(@alice)
      assert {200, %{"reset_until" => nil}} = as_sukhi(:get, @account <> "?sub=u1")
    end

    test "another account that has the name now is told nothing and approves nothing" do
      :ok = Accounts.bind("u1", "alice")

      assert {404, _} = as_sukhi(:get, @account <> "?sub=u2")
      assert {404, _} = as_sukhi(:get, @account)

      for body <- [%{"sub" => "u2"}, %{"sub" => nil}, %{}] do
        assert {404, _} = as_sukhi(:post, @account <> "/cross_signing_reset", body)
      end

      assert AccountManagement.reset_until(@alice) == nil
    end

    test "nobody but sukhi: not the user's own token either" do
      :ok = Accounts.bind("u1", "alice")

      assert {401, _} = call(:get, @account <> "?sub=u1")
      assert {401, _} = call(:post, @account <> "/cross_signing_reset", %{"sub" => "u1"})
      assert AccountManagement.reset_until(@alice) == nil
    end
  end
end
