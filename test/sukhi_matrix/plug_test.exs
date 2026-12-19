# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.PlugTest do
  use ExUnit.Case, async: false

  import Plug.Test

  defp get(path), do: SukhiMatrix.Plug.call(conn(:get, path), [])
  defp web(conn), do: SukhiMatrix.Web.call(conn, [])

  defp json!(conn) do
    assert ["application/json" <> _] = Plug.Conn.get_resp_header(conn, "content-type")
    JSON.decode!(conn.resp_body)
  end

  test "an endpoint the server does not implement is 404 M_UNRECOGNIZED" do
    conn = SukhiMatrix.Plug.call(conn(:get, "/_matrix/client/v3/voip/turnServer"), [])

    assert conn.status == 404
    assert ["application/json" <> _] = Plug.Conn.get_resp_header(conn, "content-type")
    assert %{"errcode" => "M_UNRECOGNIZED"} = JSON.decode!(conn.resp_body)
  end

  test "a preflight is answered for any path, without a token" do
    conn = web(conn(:options, "/_matrix/client/v3/sync"))

    assert conn.status == 204
    assert Plug.Conn.get_resp_header(conn, "access-control-allow-origin") == ["*"]

    assert ["GET, POST, PUT, DELETE, OPTIONS"] =
             Plug.Conn.get_resp_header(conn, "access-control-allow-methods")
  end

  test "errors are readable from another origin, and HEAD is GET without the body" do
    conn = web(conn(:get, "/_matrix/client/v3/sync"))
    assert conn.status == 401
    assert Plug.Conn.get_resp_header(conn, "access-control-allow-origin") == ["*"]

    conn = web(conn(:head, "/_matrix/client/versions"))
    assert conn.status == 200
    assert conn.resp_body == ""
  end

  test "a body that is not JSON, or too large, is refused" do
    post = fn body ->
      conn(:post, "/_matrix/client/v3/createRoom", body)
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> web()
    end

    conn = post.("{nope")
    assert conn.status == 400
    assert %{"errcode" => "M_NOT_JSON"} = json!(conn)

    conn = post.(JSON.encode!(%{"name" => String.duplicate("a", 1_000_001)}))
    assert conn.status == 413
    assert %{"errcode" => "M_TOO_LARGE"} = json!(conn)
  end

  test "an upload's body is left unread, whatever it says it is" do
    conn =
      conn(:post, "/_matrix/media/v3/upload", "{not json")
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> web()

    # past the body parser, to the sign-in check
    assert conn.status == 401
  end

  test "federation version names the software and its version" do
    conn = get("/_matrix/federation/v1/version")

    assert conn.status == 200
    assert %{"server" => %{"name" => "sukhi-matrix", "version" => "0.1.0"}} = json!(conn)
  end

  test "well-known server sends other servers to the server name on 443" do
    conn = get("/.well-known/matrix/server")

    assert conn.status == 200
    assert json!(conn) == %{"m.server" => "sukhi.social:443"}
  end

  test "a server name with a port is sent as it is" do
    prev = Application.fetch_env!(:sukhi_matrix, :server_name)
    on_exit(fn -> Application.put_env(:sukhi_matrix, :server_name, prev) end)
    Application.put_env(:sukhi_matrix, :server_name, "localhost:4000")

    assert json!(get("/.well-known/matrix/server")) == %{"m.server" => "localhost:4000"}
  end

  test "well-known client gives the homeserver URL, readable from another origin" do
    conn = get("/.well-known/matrix/client")

    assert conn.status == 200
    assert json!(conn) == %{"m.homeserver" => %{"base_url" => "https://sukhi.social"}}
    assert Plug.Conn.get_resp_header(conn, "access-control-allow-origin") == ["*"]
  end

  test "a known path with another method is 405 M_UNRECOGNIZED" do
    conn = SukhiMatrix.Plug.call(conn(:post, "/_matrix/federation/v1/version"), [])

    assert conn.status == 405
    assert %{"errcode" => "M_UNRECOGNIZED"} = json!(conn)
  end

  test "an unknown well-known file is 404 M_UNRECOGNIZED" do
    assert get("/.well-known/matrix/support").status == 404
  end

  test "versions are served to anyone" do
    conn = get("/_matrix/client/versions")

    assert conn.status == 200
    assert %{"versions" => versions} = json!(conn)
    assert "v1.15" in versions
  end

  test "the old login says there is no flow to use" do
    assert json!(get("/_matrix/client/v3/login")) == %{"flows" => []}
  end

  test "an endpoint that needs a user is 401 M_MISSING_TOKEN without one" do
    for {method, path} <- [
          {:get, "/_matrix/client/v3/account/whoami"},
          {:get, "/_matrix/client/v3/profile/%40alice%3Asukhi.social"},
          {:put, "/_matrix/client/v3/profile/%40alice%3Asukhi.social/displayname"},
          {:post, "/_matrix/media/v3/upload"},
          {:get, "/_matrix/client/v1/media/config"},
          {:get, "/_matrix/client/v1/media/download/sukhi.social/abc/cat.png"},
          {:get, "/_matrix/client/v1/media/thumbnail/sukhi.social/abc"},
          {:get, "/_matrix/client/v3/sync"},
          {:post, "/_matrix/client/v3/createRoom"},
          {:put, "/_matrix/client/v3/rooms/%21abc%3Asukhi.social/send/m.room.message/t1"},
          {:get, "/_matrix/client/v3/rooms/%21abc%3Asukhi.social/state/m.room.name"},
          {:put, "/_matrix/client/v3/rooms/%21abc%3Asukhi.social/state/m.room.name/"},
          {:get, "/_matrix/client/v3/user/%40alice%3Asukhi.social/account_data/m.direct"},
          {:put,
           "/_matrix/client/v3/user/%40alice%3Asukhi.social/rooms/%21abc%3Asukhi.social/account_data/m.tag"},
          {:get, "/_matrix/client/v3/pushrules/"},
          {:get, "/_matrix/client/v3/pushrules/global/"},
          {:put, "/_matrix/client/v3/pushrules/global/content/cake"},
          {:delete, "/_matrix/client/v3/pushrules/global/content/cake"},
          {:put, "/_matrix/client/v3/pushrules/global/override/.m.rule.master/enabled"},
          {:post, "/_matrix/client/v3/keys/upload"},
          {:post, "/_matrix/client/v3/keys/query"},
          {:post, "/_matrix/client/v3/keys/claim"},
          {:get, "/_matrix/client/v3/keys/changes"},
          {:post, "/_matrix/client/v3/keys/device_signing/upload"},
          {:post, "/_matrix/client/v3/keys/signatures/upload"},
          {:put, "/_matrix/client/v3/sendToDevice/m.room_key_request/t1"},
          {:put, "/_matrix/client/v3/rooms/!r:sukhi.social/typing/@a:sukhi.social"},
          {:post, "/_matrix/client/v3/rooms/!r:sukhi.social/receipt/m.read/$e"},
          {:post, "/_matrix/client/v3/rooms/!r:sukhi.social/read_markers"},
          {:get, "/_matrix/client/v3/directory/room/%23tea:sukhi.social"},
          {:put, "/_matrix/client/v3/directory/list/room/!r:sukhi.social"},
          {:get, "/_matrix/client/v3/publicRooms"},
          {:get, "/_matrix/client/v3/rooms/!r:sukhi.social/aliases"}
        ] do
      conn = SukhiMatrix.Plug.call(conn(method, path), [])
      assert conn.status == 401, "#{method} #{path}"
      assert %{"errcode" => "M_MISSING_TOKEN"} = json!(conn)
    end
  end

  test "a known client path with the wrong method is 405, before any token is asked for" do
    conn = SukhiMatrix.Plug.call(conn(:post, "/_matrix/client/v3/sync"), [])
    assert conn.status == 405

    conn =
      SukhiMatrix.Plug.call(
        conn(:delete, "/_matrix/client/v3/rooms/%21abc%3Asukhi.social/state/m.room.name"),
        []
      )

    assert conn.status == 405
  end
end
