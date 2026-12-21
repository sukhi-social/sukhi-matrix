# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.AppServiceTest do
  # Application services: their registrations, acting as a user of theirs,
  # the events handed to them and what we ask of them. The service is played
  # by Req.Test.
  use SukhiMatrix.DataCase, async: false
  use Oban.Testing, repo: SukhiMatrix.Repo

  import Plug.Test

  alias SukhiMatrix.{Accounts, AppService, Auth, Room, Store}
  alias SukhiMatrix.AppService.{Outbox, Registration, Users}
  alias SukhiMatrix.Auth.Issuer

  @as_token String.duplicate("a", 40)
  @hs_token String.duplicate("h", 40)
  @loka "@loka:sukhi.social"
  @kodama "@loka_kodama:sukhi.social"
  @alice "@alice:sukhi.social"

  @registration %{
    "id" => "loka",
    "url" => "https://loka.example/",
    "as_token" => @as_token,
    "hs_token" => @hs_token,
    "sender_localpart" => "loka",
    "namespaces" => %{
      "users" => [%{"exclusive" => true, "regex" => "@loka_.*:sukhi\\.social"}],
      "aliases" => [%{"exclusive" => true, "regex" => "#loka_.*:sukhi\\.social"}],
      "rooms" => []
    }
  }

  setup do
    Issuer.forget()

    on_exit(fn ->
      AppService.reset()
      Issuer.forget()
    end)

    set([@registration])
    :ok
  end

  defp parse!(map, opts \\ []) do
    {:ok, reg} = Registration.parse(map, opts)
    reg
  end

  defp set(maps), do: AppService.set(Enum.map(maps, &parse!/1))

  defp call(method, path, body), do: call(method, path, body, [])

  defp call(method, path, body, opts) do
    token = Keyword.get(opts, :token, @as_token)
    path = path <> Keyword.get(opts, :query, "")

    conn =
      if body, do: conn(method, path, JSON.encode!(body)), else: conn(method, path)

    conn = Plug.Conn.put_req_header(conn, "content-type", "application/json")

    conn =
      if token,
        do: Plug.Conn.put_req_header(conn, "authorization", "Bearer " <> token),
        else: conn

    SukhiMatrix.Web.call(conn, [])
  end

  defp json(conn), do: JSON.decode!(conn.resp_body)

  defp register!(user_id \\ @kodama) do
    name = user_id |> String.trim_leading("@") |> String.split(":") |> hd()

    conn =
      call(:post, "/_matrix/client/v3/register", %{
        "type" => "m.login.application_service",
        "username" => name
      })

    assert conn.status == 200, conn.resp_body
    assert json(conn) == %{"user_id" => user_id}
  end

  defp as(user_id), do: "?user_id=" <> URI.encode_www_form(user_id)

  # the service: answers every request with `handler`, and tells the test what came
  defp service(handler) do
    test = self()

    Req.Test.stub(AppService, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      send(
        test,
        {:as_request, conn.method, conn.request_path,
         Plug.Conn.get_req_header(conn, "authorization"),
         if(body == "", do: nil, else: JSON.decode!(body))}
      )

      handler.(conn)
    end)
  end

  defp ok(conn), do: Req.Test.json(conn, %{})

  describe "registrations" do
    test "are read from a map, and the tokens do not show" do
      reg = parse!(@registration)
      assert reg.url == "https://loka.example"
      assert reg.server_name == "sukhi.social"
      assert Registration.sender(reg) == @loka
      refute inspect(reg) =~ @as_token
      refute inspect(reg) =~ @hs_token

      assert Registration.match?(reg, :users, @kodama)
      refute Registration.match?(reg, :users, "@loka_x:other.test")
      # the whole ID: not a prefix of one
      refute Registration.match?(reg, :users, @kodama <> "x:y")
      assert Registration.exclusive?(reg, :aliases, "#loka_room:sukhi.social")
    end

    test "a url that is not https, a token that is short or the same, a regex that is wrong, are refused" do
      bad = fn changes -> Registration.parse(Map.merge(@registration, changes)) end

      assert {:error, "loka: url must be https"} = bad.(%{"url" => "http://loka.example"})
      assert {:error, _} = bad.(%{"url" => "ftp://loka.example"})
      assert {:error, _} = bad.(%{"url" => "loka.example"})
      assert {:error, "loka: as_token must be at least 32" <> _} = bad.(%{"as_token" => "short"})

      assert {:error, "loka: as_token and hs_token must differ"} =
               bad.(%{"hs_token" => @as_token})

      assert {:error, _} = bad.(%{"id" => ""})
      assert {:error, _} = bad.(%{"sender_localpart" => "Bad Name"})

      assert {:error, "loka: users regex does not compile"} =
               bad.(%{"namespaces" => %{"users" => [%{"regex" => "(unclosed"}]}})

      assert {:error, _} = bad.(%{"namespaces" => %{"users" => [%{"exclusive" => true}]}})
      assert {:ok, %{url: nil}} = bad.(%{"url" => nil})
    end

    test "http is allowed only when development asks for it" do
      Application.put_env(:sukhi_matrix, :allow_http_appservice, true)
      on_exit(fn -> Application.delete_env(:sukhi_matrix, :allow_http_appservice) end)

      assert {:ok, %{url: "http://localhost:9000"}} =
               Registration.parse(%{@registration | "url" => "http://localhost:9000"})
    end

    test "the tokens may come from the environment or from files" do
      dir = Path.join(System.tmp_dir!(), "as-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      File.write!(Path.join(dir, "hs"), @hs_token <> "\n")

      file = Map.drop(@registration, ["as_token", "hs_token"]) |> Map.put("hs_token_file", "hs")

      env = fn
        "MATRIX_APPSERVICE_LOKA_AS_TOKEN" -> @as_token
        _ -> nil
      end

      assert {:ok, reg} = Registration.parse(file, dir: dir, env: env)
      assert reg.as_token == @as_token
      assert reg.hs_token == @hs_token

      assert {:error, "loka: as_token is required"} =
               Registration.parse(file, dir: dir, env: fn _ -> nil end)

      assert {:error, "loka: hs_token_file cannot be read" <> _} =
               Registration.parse(%{file | "hs_token_file" => "nope"}, dir: dir, env: env)
    end

    test "a directory of files is read, and a fault in one is the fault of all" do
      dir = Path.join(System.tmp_dir!(), "as-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)

      other = %{
        @registration
        | "id" => "other",
          "as_token" => String.duplicate("b", 40),
          "hs_token" => String.duplicate("c", 40)
      }

      File.write!(Path.join(dir, "a.json"), JSON.encode!(@registration))
      File.write!(Path.join(dir, "b.json"), JSON.encode!(other))
      File.write!(Path.join(dir, "ignored.yaml"), "not: read")

      assert {:ok, [%{id: "loka"}, %{id: "other"}]} = AppService.load_dir(dir)

      File.write!(Path.join(dir, "c.json"), JSON.encode!(@registration))
      assert {:error, "two registrations have the same id"} = AppService.load_dir(dir)

      File.write!(Path.join(dir, "c.json"), "{nope")
      assert {:error, "c.json is not JSON"} = AppService.load_dir(dir)

      File.rm!(Path.join(dir, "c.json"))

      File.write!(
        Path.join(dir, "b.json"),
        JSON.encode!(Map.put(other, "server_name", "elsewhere.test"))
      )

      assert {:error, "other: this process does not answer to elsewhere.test"} =
               AppService.load_dir(dir)
    end
  end

  describe "who is calling" do
    test "the as_token is its service, in a header; the query only when asked for" do
      Req.Test.stub(SukhiMatrix.Auth, fn _ -> flunk("sukhi was asked about an as_token") end)

      assert {:ok, %Auth{user_id: @loka, appservice: "loka"}} =
               Auth.authenticate(
                 conn(:get, "/")
                 |> Plug.Conn.put_req_header("authorization", "Bearer " <> @as_token)
               )

      # a token in the query is no token at all
      assert {:error, 401, %{"errcode" => "M_MISSING_TOKEN"}} =
               Auth.authenticate(conn(:get, "/?access_token=" <> @as_token))

      Application.put_env(:sukhi_matrix, :appservice_query_token, true)
      on_exit(fn -> Application.delete_env(:sukhi_matrix, :appservice_query_token) end)

      assert {:ok, %Auth{user_id: @loka}} =
               Auth.authenticate(conn(:get, "/?access_token=" <> @as_token))

      assert Users.owner(@loka) == "loka"
    end

    test "?user_id acts as a registered user in the namespace" do
      register!()
      assert {:ok, %Auth{user_id: @kodama}} = auth(@kodama)
    end

    test "a user outside the namespace is 403 M_EXCLUSIVE, an unregistered one 403 M_FORBIDDEN" do
      assert {:error, 403, %{"errcode" => "M_EXCLUSIVE"}} = auth(@alice)
      assert {:error, 403, %{"errcode" => "M_EXCLUSIVE"}} = auth("@loka_x:other.test")
      assert {:error, 403, %{"errcode" => "M_FORBIDDEN"}} = auth(@kodama)

      conn = call(:get, "/_matrix/client/v3/joined_rooms", nil, query: as(@alice))
      assert conn.status == 403
      assert %{"errcode" => "M_EXCLUSIVE"} = json(conn)
    end

    test "another token goes to sukhi as before" do
      test = self()

      Req.Test.stub(SukhiMatrix.Auth, fn conn ->
        send(test, {:sukhi, conn.request_path})
        Plug.Conn.send_resp(conn, 404, "")
      end)

      assert {:error, 503, _} =
               Auth.authenticate(
                 conn(:get, "/")
                 |> Plug.Conn.put_req_header(
                   "authorization",
                   "Bearer " <> String.duplicate("z", 40)
                 )
               )

      assert_received {:sukhi, _}
    end

    test "a sukhi account cannot be a name the service holds" do
      claims = %{
        "active" => true,
        "sub" => "u9",
        "username" => "loka_kodama",
        "scope" => "urn:matrix:client:api:* urn:matrix:client:device:ABC"
      }

      sukhi(claims)

      assert {:error, 403, %{"errcode" => "M_EXCLUSIVE"}} =
               Auth.authenticate(
                 conn(:get, "/")
                 |> Plug.Conn.put_req_header("authorization", "Bearer sukhi-token")
               )

      # the service's own user too
      sukhi(%{claims | "username" => "loka"})

      assert {:error, 403, %{"errcode" => "M_EXCLUSIVE"}} =
               Auth.authenticate(
                 conn(:get, "/")
                 |> Plug.Conn.put_req_header("authorization", "Bearer sukhi-token")
               )

      # a name outside it is as it was
      sukhi(%{claims | "username" => "alice"})

      assert {:ok, %{user_id: @alice, appservice: nil}} =
               Auth.authenticate(
                 conn(:get, "/")
                 |> Plug.Conn.put_req_header("authorization", "Bearer sukhi-token")
               )
    end
  end

  defp auth(user_id) do
    Auth.authenticate(
      conn(:get, "/?user_id=" <> URI.encode_www_form(user_id))
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> @as_token)
    )
  end

  defp sukhi(claims) do
    issuer = "https://sukhi.social/"

    Req.Test.stub(SukhiMatrix.Auth, fn
      %{request_path: "/.well-known/oauth-authorization-server"} = conn ->
        Req.Test.json(conn, %{
          "issuer" => issuer,
          "introspection_endpoint" => issuer <> "oauth/introspect"
        })

      %{request_path: "/oauth/introspect"} = conn ->
        Req.Test.json(conn, claims)
    end)

    Issuer.forget()
  end

  describe "register" do
    test "makes a user of the namespace, once" do
      register!()
      assert Users.owner(@kodama) == "loka"

      conn =
        call(:post, "/_matrix/client/v3/register", %{
          "type" => "m.login.application_service",
          "username" => "loka_kodama"
        })

      assert conn.status == 400
      assert %{"errcode" => "M_USER_IN_USE"} = json(conn)
    end

    test "a name outside the namespace, a sukhi account's name, and a bad name are refused" do
      reg = fn name ->
        call(:post, "/_matrix/client/v3/register", %{
          "type" => "m.login.application_service",
          "username" => name
        })
      end

      assert %{"errcode" => "M_EXCLUSIVE"} = json(reg.("alice"))
      assert %{"errcode" => "M_INVALID_USERNAME"} = json(reg.("Loka Kodama"))

      set([
        put_in(@registration, ["namespaces", "users"], [
          %{"exclusive" => false, "regex" => "@.*:sukhi\\.social"}
        ])
      ])

      :ok = Accounts.bind("u1", "alice")
      assert %{"errcode" => "M_USER_IN_USE"} = json(reg.("alice"))
      assert reg.("bob").status == 200
    end

    test "nobody but a service registers" do
      conn =
        call(
          :post,
          "/_matrix/client/v3/register",
          %{"type" => "m.login.application_service", "username" => "x"},
          token: nil
        )

      assert conn.status == 403
      assert %{"errcode" => "M_FORBIDDEN"} = json(conn)

      conn =
        call(
          :post,
          "/_matrix/client/v3/register",
          %{"type" => "m.login.password", "username" => "x"},
          token: String.duplicate("q", 40)
        )

      assert conn.status == 403
    end
  end

  describe "acting as a user" do
    test "makes a room, speaks, invites, joins, leaves and has a profile" do
      register!()
      q = as(@kodama)

      conn =
        call(
          :post,
          "/_matrix/client/v3/createRoom",
          %{"name" => "kodama room", "room_alias_name" => "loka_den"},
          query: q
        )

      assert conn.status == 200, conn.resp_body
      %{"room_id" => room_id} = json(conn)
      assert Store.joined_rooms(@kodama) == [room_id]

      conn =
        call(
          :put,
          "/_matrix/client/v3/rooms/#{URI.encode_www_form(room_id)}/send/m.room.message/t1",
          %{"msgtype" => "m.text", "body" => "hi"},
          query: q
        )

      assert conn.status == 200, conn.resp_body
      assert %{"event_id" => "$" <> _} = json(conn)

      conn =
        call(
          :put,
          "/_matrix/client/v3/profile/#{URI.encode_www_form(@kodama)}/displayname",
          %{"displayname" => "Kodama"},
          query: q
        )

      assert conn.status == 200, conn.resp_body

      conn =
        call(:get, "/_matrix/client/v3/profile/#{URI.encode_www_form(@kodama)}", nil, query: q)

      assert json(conn) == %{"displayname" => "Kodama"}

      # another's profile is not its to set
      conn =
        call(
          :put,
          "/_matrix/client/v3/profile/#{URI.encode_www_form(@alice)}/displayname",
          %{"displayname" => "x"},
          query: q
        )

      assert conn.status == 403

      conn =
        call(
          :post,
          "/_matrix/client/v3/rooms/#{URI.encode_www_form(room_id)}/invite",
          %{"user_id" => @alice},
          query: q
        )

      assert conn.status == 200, conn.resp_body

      conn =
        call(:post, "/_matrix/client/v3/rooms/#{URI.encode_www_form(room_id)}/leave", nil,
          query: q
        )

      assert conn.status == 200
      assert Store.joined_rooms(@kodama) == []
    end

    test "joins a room" do
      register!()
      {:ok, room_id} = Room.create(@alice, preset: "public_chat")

      conn =
        call(:post, "/_matrix/client/v3/join/#{URI.encode_www_form(room_id)}", nil,
          query: as(@kodama)
        )

      assert conn.status == 200, conn.resp_body
      assert Store.joined_rooms(@kodama) == [room_id]
    end

    test "an alias in its namespace is its own; a sukhi user cannot make one" do
      {:ok, room_id} = Room.create(@alice, preset: "public_chat")
      alice = %Auth{user_id: @alice, device_id: "D", sub: "u1"}

      assert {400, %{"errcode" => "M_EXCLUSIVE"}} =
               SukhiMatrix.Client.Directory.put_alias(alice, "#loka_mine:sukhi.social", %{
                 "room_id" => room_id
               })

      assert {400, %{"errcode" => "M_EXCLUSIVE"}} =
               SukhiMatrix.Client.create_room(alice, %{"room_alias_name" => "loka_mine"})

      assert {200, _} = SukhiMatrix.Client.create_room(alice, %{"room_alias_name" => "mine"})

      conn = call(:post, "/_matrix/client/v3/createRoom", %{"room_alias_name" => "loka_mine"})
      assert conn.status == 200, conn.resp_body
    end
  end

  describe "handing events over" do
    setup do
      register!()
      {:ok, room_id} = Room.create(@alice, preset: "public_chat")
      %{room_id: room_id}
    end

    defp say(room_id, text) do
      {:ok, id} =
        Room.submit(room_id, %{
          "type" => "m.room.message",
          "sender" => @alice,
          "content" => %{"msgtype" => "m.text", "body" => text}
        })

      id
    end

    defp join_kodama(room_id) do
      {:ok, _} =
        Room.submit(room_id, %{
          "type" => "m.room.member",
          "state_key" => @kodama,
          "sender" => @kodama,
          "content" => %{"membership" => "join"}
        })
    end

    test "a room without its users is not sent", %{room_id: room_id} do
      say(room_id, "nobody here")
      assert Outbox.pending("loka") == []
    end

    test "the events of a room its user is in are sent, in order, with the hs_token", %{
      room_id: room_id
    } do
      join_kodama(room_id)
      a = say(room_id, "one")
      b = say(room_id, "two")
      assert length(Outbox.pending("loka")) == 3
      assert_enqueued(worker: AppService.Sender, args: %{"appservice" => "loka"})

      service(&ok/1)
      assert %{success: 1} = Oban.drain_queue(queue: :appservice)

      assert_received {:as_request, "PUT", "/_matrix/app/v1/transactions/" <> txn,
                       ["Bearer " <> @hs_token], %{"events" => events}}

      assert txn != ""
      assert [%{"type" => "m.room.member"}, %{"event_id" => ^a}, %{"event_id" => ^b}] = events
      assert Enum.all?(events, &(&1["room_id"] == room_id and not Map.has_key?(&1, "hashes")))
      assert Outbox.pending("loka") == []
    end

    test "a failure is recorded and tried again as the same transaction, with nothing out of order",
         %{room_id: room_id} do
      join_kodama(room_id)
      first = say(room_id, "one")

      service(&Plug.Conn.send_resp(&1, 502, "down"))
      assert %{failure: 1, success: 0} = Oban.drain_queue(queue: :appservice)

      assert_received {:as_request, "PUT", "/_matrix/app/v1/transactions/" <> txn, _,
                       %{"events" => [_, _]}}

      assert [%{attempts: 1, last_error: "status 502"}, %{attempts: 1}] = Outbox.pending("loka")

      # an event made meanwhile waits behind the batch
      later = say(room_id, "two")

      service(&ok/1)
      Oban.drain_queue(queue: :appservice, with_scheduled: true)

      assert_received {:as_request, "PUT", "/_matrix/app/v1/transactions/" <> ^txn, _,
                       %{"events" => [%{"type" => "m.room.member"}, %{"event_id" => ^first}]}}

      assert_received {:as_request, "PUT", "/_matrix/app/v1/transactions/" <> txn2, _,
                       %{"events" => [%{"event_id" => ^later}]}}

      assert txn2 != txn
      assert Outbox.pending("loka") == []
    end

    test "a transaction holds at most 100 events", %{room_id: room_id} do
      join_kodama(room_id)
      for n <- 1..104, do: say(room_id, "m#{n}")
      service(&ok/1)
      Oban.drain_queue(queue: :appservice)

      assert_received {:as_request, "PUT", _, _, %{"events" => first}}
      assert_received {:as_request, "PUT", _, _, %{"events" => second}}
      assert {length(first), length(second)} == {100, 5}
    end

    test "after the last try, what waits is dropped", %{room_id: room_id} do
      join_kodama(room_id)
      service(&Plug.Conn.send_resp(&1, 500, ""))
      job = %Oban.Job{args: %{"appservice" => "loka"}, attempt: 20, max_attempts: 20}
      assert {:cancel, "status 500"} = AppService.Sender.perform(job)
      assert Outbox.pending("loka") == []
    end

    test "an invite of its user, a user of its own, a room by ID or alias are its events too" do
      {:ok, room_id} = Room.create(@alice, preset: "private_chat")

      {:ok, _} =
        Room.submit(room_id, %{
          "type" => "m.room.member",
          "state_key" => @kodama,
          "sender" => @alice,
          "content" => %{"membership" => "invite"}
        })

      assert [_] = Outbox.pending("loka")

      # an alias
      {:ok, aliased} = Room.create(@alice, preset: "public_chat")
      :ok = Store.Directory.put_alias("#loka_den:sukhi.social", aliased, @alice)
      say(aliased, "in the den")
      assert length(Outbox.pending("loka")) == 2

      # a room namespace
      set([
        put_in(@registration, ["namespaces", "rooms"], [%{"exclusive" => false, "regex" => "!.*"}])
      ])

      before = length(Outbox.pending("loka"))
      {:ok, any} = Room.create(@alice, preset: "public_chat")
      say(any, "x")
      assert length(Outbox.pending("loka")) > before
    end

    test "a service with no url is sent nothing", %{room_id: room_id} do
      set([%{@registration | "url" => nil}])
      join_kodama(room_id)
      assert Outbox.pending("loka") == []
    end

    test "two services each have their own queue", %{room_id: room_id} do
      other = %{
        @registration
        | "id" => "other",
          "as_token" => String.duplicate("b", 40),
          "hs_token" => String.duplicate("c", 40),
          "sender_localpart" => "other",
          "namespaces" => %{}
      }

      set([@registration, other])
      join_kodama(room_id)
      assert [_] = Outbox.pending("loka")
      assert Outbox.pending("other") == []
    end
  end

  describe "asking the service" do
    test "an unknown user of its namespace is asked, and known once the service has made it" do
      service(fn conn ->
        assert conn.request_path == "/_matrix/app/v1/users/%40loka_new%3Asukhi.social"
        {:ok, _} = Users.register("loka", "@loka_new:sukhi.social") |> then(&{:ok, &1})
        ok(conn)
      end)

      assert :registered = AppService.ensure_user("@loka_new:sukhi.social")
      assert_received {:as_request, "GET", _, ["Bearer " <> @hs_token], nil}
      assert Users.owner("@loka_new:sukhi.social") == "loka"
    end

    test "404 is no such user, and users outside every namespace are not asked" do
      service(&Plug.Conn.send_resp(&1, 404, "{}"))
      assert :unknown = AppService.ensure_user("@loka_nope:sukhi.social")
      assert :unknown = AppService.ensure_user(@alice)
      assert_received {:as_request, "GET", "/_matrix/app/v1/users/" <> _, _, _}
      refute_received {:as_request, _, _, _, _}
    end

    test "an alias of its namespace is asked and, if made, resolves" do
      {:ok, room_id} = Room.create(@alice, preset: "public_chat")

      service(fn conn ->
        assert conn.request_path == "/_matrix/app/v1/rooms/%23loka_den%3Asukhi.social"
        :ok = Store.Directory.put_alias("#loka_den:sukhi.social", room_id, @alice)
        ok(conn)
      end)

      alice = %Auth{user_id: @alice, device_id: "D", sub: "u1"}

      assert {200, %{"room_id" => ^room_id}} =
               SukhiMatrix.Client.Directory.resolve(alice, "#loka_den:sukhi.social")

      assert {404, _} = SukhiMatrix.Client.Directory.resolve(alice, "#plain:sukhi.social")
    end

    test "a profile of an unknown user of the namespace is asked once" do
      service(&Plug.Conn.send_resp(&1, 404, "{}"))
      alice = %Auth{user_id: @alice, device_id: "D", sub: "u1"}
      assert {404, _} = SukhiMatrix.Client.Profile.get(alice, "@loka_ghost:sukhi.social")
      assert_received {:as_request, "GET", "/_matrix/app/v1/users/" <> _, _, _}
    end

    test "ping" do
      service(&ok/1)
      conn = call(:post, "/_matrix/client/v1/appservice/loka/ping", %{"transaction_id" => "t9"})
      assert conn.status == 200
      assert %{"duration_ms" => ms} = json(conn)
      assert is_integer(ms)

      assert_received {:as_request, "POST", "/_matrix/app/v1/ping", ["Bearer " <> @hs_token],
                       %{"transaction_id" => "t9"}}

      # another service's, or a bad answer
      assert call(:post, "/_matrix/client/v1/appservice/other/ping", %{}).status == 403
      service(&Plug.Conn.send_resp(&1, 500, ""))
      conn = call(:post, "/_matrix/client/v1/appservice/loka/ping", %{})
      assert conn.status == 502
      assert %{"errcode" => "M_BAD_STATUS"} = json(conn)

      Req.Test.stub(AppService, &Req.Test.transport_error(&1, :timeout))
      assert call(:post, "/_matrix/client/v1/appservice/loka/ping", %{}).status == 504
      Req.Test.stub(AppService, &Req.Test.transport_error(&1, :econnrefused))
      assert call(:post, "/_matrix/client/v1/appservice/loka/ping", %{}).status == 502
    end

    test "nothing is called that is not https, and a redirect is not followed" do
      reg = %{parse!(@registration) | url: "http://loka.example"}
      assert {:error, :not_configured} = AppService.Client.get(reg, "/users/x")

      test = self()

      Req.Test.stub(AppService, fn conn ->
        send(test, {:hit, conn.request_path})

        conn
        |> Plug.Conn.put_resp_header("location", "https://evil.example/")
        |> Plug.Conn.send_resp(302, "")
      end)

      assert {:ok, 302, _} = AppService.Client.get(parse!(@registration), "/users/x")
      assert_received {:hit, _}
      refute_received {:hit, _}
    end
  end

  describe "catching up after being away" do
    setup do
      register!()
      {:ok, room_id} = Room.create(@alice, preset: "public_chat")

      {:ok, other} = Room.create(@alice, preset: "public_chat")

      {:ok, _} =
        Room.submit(room_id, %{
          "type" => "m.room.member",
          "state_key" => @kodama,
          "sender" => @kodama,
          "content" => %{"membership" => "join"}
        })

      %{room_id: room_id, other: other}
    end

    defp messages(room_id, query, user \\ @kodama) do
      call(:get, "/_matrix/client/v3/rooms/#{URI.encode_www_form(room_id)}/messages", nil,
        query: "?user_id=" <> URI.encode_www_form(user) <> query
      )
    end

    test "joined_rooms as a user of the service is that user's rooms only", %{
      room_id: room_id,
      other: other
    } do
      conn = call(:get, "/_matrix/client/v3/joined_rooms", nil, query: as(@kodama))
      assert json(conn) == %{"joined_rooms" => [room_id]}
      refute other in json(conn)["joined_rooms"]

      # the service's own user has none of them
      conn = call(:get, "/_matrix/client/v3/joined_rooms", nil)
      assert json(conn) == %{"joined_rooms" => []}
    end

    test "messages are read by a user who is joined, and not by one who is not", %{
      room_id: room_id,
      other: other
    } do
      say(room_id, "hello")
      conn = messages(room_id, "&dir=b")
      assert conn.status == 200
      assert Enum.any?(json(conn)["chunk"], &(&1["content"]["body"] == "hello"))

      conn = messages(other, "&dir=b")
      assert conn.status == 403
      assert %{"errcode" => "M_FORBIDDEN"} = json(conn)
    end

    test "dir=f from an event ID reads what came after it, page by page", %{room_id: room_id} do
      a = say(room_id, "a")
      b = say(room_id, "b")
      c = say(room_id, "c")
      d = say(room_id, "d")

      conn = messages(room_id, "&dir=f&limit=2&from=" <> URI.encode_www_form(a))
      assert conn.status == 200
      page = json(conn)
      assert Enum.map(page["chunk"], & &1["event_id"]) == [b, c]
      assert is_binary(page["end"])

      conn = messages(room_id, "&dir=f&limit=2&from=" <> URI.encode_www_form(page["end"]))
      page = json(conn)
      assert Enum.map(page["chunk"], & &1["event_id"]) == [d]
      refute Map.has_key?(page, "end")
    end

    test "an event that is not in the room is 404; history cannot be read forwards", %{
      room_id: room_id,
      other: other
    } do
      elsewhere = say(other, "elsewhere")

      for id <- ["$nope", elsewhere] do
        conn = messages(room_id, "&dir=f&from=" <> URI.encode_www_form(id))
        assert conn.status == 404
        assert %{"errcode" => "M_NOT_FOUND"} = json(conn)
      end

      assert ["$old"] = Store.put_history(room_id, [history_pdu(room_id)])
      conn = messages(room_id, "&dir=f&from=%24old")
      assert conn.status == 400
      assert %{"errcode" => "M_INVALID_PARAM"} = json(conn)

      # backwards is as it was: an event ID is no token there
      assert messages(room_id, "&dir=b&from=" <> URI.encode_www_form(elsewhere)).status == 400
    end

    defp history_pdu(room_id) do
      %{
        "event_id" => "$old",
        "room_id" => room_id,
        "type" => "m.room.message",
        "sender" => @alice,
        "content" => %{"body" => "old"},
        "depth" => 1,
        "origin_server_ts" => 1
      }
    end

    test "the log says which service and how many were dropped", %{room_id: room_id} do
      say(room_id, "x")
      service(&Plug.Conn.send_resp(&1, 500, ""))
      job = %Oban.Job{args: %{"appservice" => "loka"}, attempt: 20, max_attempts: 20}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:cancel, _} = AppService.Sender.perform(job)
        end)

      assert log =~ "appservice loka has not answered for days; 2 waiting rows dropped"
    end
  end
end
