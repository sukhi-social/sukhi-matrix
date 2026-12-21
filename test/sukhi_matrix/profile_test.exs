# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.ProfileTest do
  # sukhi is played by Req.Test: its profile API and the avatar it serves.
  use SukhiMatrix.DataCase, async: false

  import Plug.Test

  alias SukhiMatrix.{Auth, Client, ServerKeys}
  alias SukhiMatrix.Client.{Media, Profile}

  @alice %Auth{user_id: "@alice:sukhi.social", device_id: "ALICEPHONE", sub: "sub"}
  @picture "https://sukhi.social/uploads/acc/me.png"
  @png <<0x89, "PNG\r\n", 0x1A, 0x0A, 0::32, "IEND", 0::32>>

  setup do
    :persistent_term.put({ServerKeys, :keys}, %{current: ServerKeys.new_key(), old: []})
    on_exit(&ServerKeys.forget/0)
  end

  defp sukhi(account) do
    test = self()

    Req.Test.stub(SukhiMatrix.Auth, fn
      %{request_path: "/oauth/resource/users/alice"} = conn ->
        assert ["Basic " <> _] = Plug.Conn.get_req_header(conn, "authorization")
        Req.Test.json(conn, Map.merge(%{"username" => "alice"}, account))

      %{request_path: "/uploads/acc/me.png"} = conn ->
        send(test, :fetched)
        assert Plug.Conn.get_req_header(conn, "authorization") == []
        conn |> Plug.Conn.put_resp_content_type("image/png") |> Plug.Conn.send_resp(200, @png)

      conn ->
        Plug.Conn.send_resp(conn, 404, "")
    end)
  end

  test "the name and picture are sukhi's, the picture copied here once" do
    sukhi(%{"display_name" => "Alice", "avatar_url" => @picture})

    assert {200, %{"displayname" => "Alice", "avatar_url" => "mxc://sukhi.social/" <> id = mxc}} =
             Profile.get(@alice, @alice.user_id)

    assert {200, %{"avatar_url" => ^mxc}} = Profile.get(@alice, @alice.user_id, "avatar_url")
    assert_received :fetched
    refute_received :fetched

    sent = Media.download(conn(:get, "/"), @alice, "sukhi.social", id)
    assert sent.resp_body == @png
  end

  test "a picture somewhere else is not fetched, and an unset name is not found" do
    sukhi(%{"display_name" => nil, "avatar_url" => "https://elsewhere.example/me.png"})

    assert {200, profile} = Profile.get(@alice, @alice.user_id)
    assert profile == %{}
    assert {404, _} = Profile.get(@alice, @alice.user_id, "displayname")
  end

  test "nobody, another server's user (asked of that server), and sukhi out of reach" do
    assert {404, _} = Profile.get(@alice, "@nobody:sukhi.social")
    # no server answers for matrix.org in tests
    assert {503, _} = Profile.get(@alice, "@alice:matrix.org")

    Req.Test.stub(SukhiMatrix.Auth, &Plug.Conn.send_resp(&1, 503, ""))
    assert {503, _} = Profile.get(@alice, @alice.user_id)
    assert Profile.own(@alice) == %{}
  end

  test "it is changed in sukhi, not here" do
    assert {403, _} = Profile.put(@alice, @alice.user_id, "displayname")
    assert {403, _} = Profile.put(@alice, "@bob:sukhi.social", "displayname")
  end

  test "a room made carries the creator's name" do
    sukhi(%{"display_name" => "Alice", "avatar_url" => nil})

    assert {200, %{"room_id" => room_id}} = Client.create_room(@alice, %{})
    assert {200, %{"joined" => joined}} = Client.joined_members(@alice, room_id)
    assert joined[@alice.user_id]["display_name"] == "Alice"
  end
end
