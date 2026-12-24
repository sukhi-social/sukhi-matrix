# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Plug do
  @moduledoc """
  The routes of the Matrix APIs (`SukhiMatrix.Web` is what stands in front).

  Server discovery, for other servers and clients to find out what to check
  against; none of these needs a caller to be anyone:

    * `GET /_matrix/key/v2/server`: our signing keys, signed
      (`SukhiMatrix.ServerKeys`)
    * `GET /_matrix/federation/v1/version`: what software answers
    * `GET /.well-known/matrix/server`: other servers, reach us on 443
    * `GET /.well-known/matrix/client`: clients, the homeserver's URL

  The Client-Server API for this server's own users (`SukhiMatrix.Client`):
  versions, sign-in by OAuth (`auth_metadata`, which is sukhi's), whoami,
  capabilities, filters, rooms and `/sync`; account data and push rules
  (`SukhiMatrix.Client.AccountData`), encryption keys and to-device messages
  (`SukhiMatrix.Client.Keys`), the user's own devices
  (`SukhiMatrix.Client.Devices`), typing, receipts and the read marker
  (`SukhiMatrix.Client.Ephemeral`), room aliases and the room directory
  (`SukhiMatrix.Client.Directory`) and files (`SukhiMatrix.Client.Media`).
  Each of these but `versions`,
  `auth_metadata` and `login` needs a user: `SukhiMatrix.Auth` says who,
  here, before the endpoint runs, and nothing behind it asks again.

  The Server-Server API, for other servers (`SukhiMatrix.Federation.Server`),
  each call proved by its `X-Matrix` header (`SukhiMatrix.Federation.Auth`):
  `make_join`, `send_join`, `make_leave`, `send_leave`, `invite`, `send`,
  `state`, `state_ids`, `event`, `backfill`, `get_missing_events`,
  `user/keys/query`, `user/keys/claim`,
  `query/directory`, `query/profile`.

  Profiles are sukhi's (`SukhiMatrix.Client.Profile`).

  And three for sukhi itself, which proves it is sukhi with the same client ID
  and secret this server shows it (`SukhiMatrix.Auth.sukhi?/1`), served by
  `SukhiMatrix.Internal`: `GET /_sukhi/v1/users/{localpart}`, what its settings
  page shows of the user; `POST .../cross_signing_reset`, the user said yes to
  new cross-signing keys; `DELETE .../devices/{deviceId}`, a device was signed
  out.

  Every other path gets what the spec gives for an endpoint a server does not
  implement: 404 `M_UNRECOGNIZED`; a known path with the wrong method gets
  405 `M_UNRECOGNIZED` (Client-Server API, "Common error codes"). A client
  reads that as "this server does not do that", not as "something is broken".
  """

  @behaviour Plug

  import Plug.Conn

  alias SukhiMatrix.{Auth, Client, Internal, ServerKeys}
  alias SukhiMatrix.Federation
  alias SukhiMatrix.Federation.Server
  alias SukhiMatrix.Client.{AccountData, Devices, Directory, Ephemeral, Keys, Media, Profile}

  @unrecognized JSON.encode!(%{"errcode" => "M_UNRECOGNIZED", "error" => "Unrecognized request"})

  @impl true
  def init(opts), do: opts

  @impl true
  # HEAD arrives as GET: `SukhiMatrix.Web` runs Plug.Head first.
  def call(%Plug.Conn{method: method, path_info: path} = conn, _opts) do
    case segments(path) do
      {:ok, segments} ->
        case route(segments) do
          nil -> unrecognized(conn)
          {who, methods} -> serve(conn, who, Map.get(methods, method))
        end

      :error ->
        reply(conn, {400, %{"errcode" => "M_INVALID_PARAM", "error" => "Malformed path"}})
    end
  end

  # Room IDs, event IDs and user IDs come percent-encoded in the path
  # (`%21abc%3Asukhi.social`).
  defp segments(path) do
    {:ok, Enum.map(path, &URI.decode/1)}
  rescue
    ArgumentError -> :error
  end

  defp serve(conn, _who, nil), do: wrong_method(conn)
  defp serve(conn, :public, endpoint), do: answer(conn, endpoint.(conn, nil))

  defp serve(conn, :user, endpoint) do
    case Auth.authenticate(conn) do
      {:ok, who} -> answer(conn, endpoint.(conn, who))
      {:error, status, body} -> reply(conn, {status, body})
    end
  end

  # Another server, proved by its X-Matrix header (`SukhiMatrix.Federation.Auth`).
  defp serve(conn, :server, endpoint) do
    case Federation.Auth.verify(federation_request(conn)) do
      {:ok, caller} -> answer(conn, endpoint.(conn, caller))
      {status, body} -> reply(conn, {status, body})
    end
  end

  defp serve(conn, :sukhi, endpoint) do
    if Auth.sukhi?(conn),
      do: answer(conn, endpoint.(conn, nil)),
      else: reply(conn, {401, %{"errcode" => "M_UNKNOWN_TOKEN", "error" => "Not sukhi"}})
  end

  # An endpoint answers `{status, body}`; one that reads the body hands back
  # the connection it read from; one that sends a file has sent it.
  defp answer(_conn, %Plug.Conn{} = sent), do: sent
  defp answer(_conn, {%Plug.Conn{} = conn, result}), do: reply(conn, result)
  defp answer(conn, result), do: reply(conn, result)

  # The paths served, each with who may call it (`:public`, or `:user`
  # after `Auth`) and what each method does. `/_matrix/key/v2/server/{keyId}`
  # is the deprecated form; servers still send it, and the answer is the same.
  defp route(["_matrix", "key", "v2", "server"]), do: get(&keys/2)
  defp route(["_matrix", "key", "v2", "server", _key_id]), do: get(&keys/2)
  defp route(["_matrix", "federation", "v1", "version"]), do: get(&version/2)
  defp route([".well-known", "matrix", "server"]), do: get(&well_known_server/2)
  defp route([".well-known", "matrix", "client"]), do: get(&well_known_client/2)

  defp route(["_matrix", "federation" | rest]), do: federation(rest)
  defp route(["_matrix", "client" | rest]), do: client(rest)
  defp route(["_matrix", "media", "v3", "upload"]), do: {:user, %{"POST" => &Media.upload/2}}

  defp route(["_sukhi", "v1", "users", localpart]) do
    {:sukhi, %{"GET" => fn conn, _ -> Internal.account(localpart, query(conn)["sub"]) end}}
  end

  defp route(["_sukhi", "v1", "users", localpart, "cross_signing_reset"]),
    do: {:sukhi, %{"POST" => fn conn, _ -> Internal.approve_reset(localpart, body(conn)) end}}

  defp route(["_sukhi", "v1", "users", localpart, "devices", device_id]),
    do: {:sukhi, %{"DELETE" => fn _, _ -> Internal.device_gone(localpart, device_id) end}}

  defp route(_), do: nil

  defp federation(["v1", "query", "directory"]),
    do: server(%{"GET" => fn conn, caller -> Server.query_directory(caller, query(conn)) end})

  defp federation(["v1", "query", "profile"]),
    do: server(%{"GET" => fn conn, caller -> Server.query_profile(caller, query(conn)) end})

  defp federation(["v1", "make_join", room, user]) do
    server(%{
      "GET" => fn conn, caller -> Server.make_join(caller, room, user, versions(conn)) end
    })
  end

  defp federation(["v1", "make_leave", room, user]),
    do: server(%{"GET" => fn _, caller -> Server.make_leave(caller, room, user) end})

  defp federation(["v2", "send_join", room, event_id]),
    do:
      server(%{
        "PUT" => fn conn, caller -> Server.send_join(caller, room, event_id, body(conn)) end
      })

  defp federation(["v2", "send_leave", room, event_id]),
    do:
      server(%{
        "PUT" => fn conn, caller -> Server.send_leave(caller, room, event_id, body(conn)) end
      })

  defp federation(["v2", "invite", room, event_id]),
    do:
      server(%{"PUT" => fn conn, caller -> Server.invite(caller, room, event_id, body(conn)) end})

  defp federation(["v1", "send", txn]),
    do: server(%{"PUT" => fn conn, caller -> Server.send(caller, txn, body(conn)) end})

  defp federation(["v1", "state", room]),
    do: server(%{"GET" => fn conn, caller -> Server.state(caller, room, query(conn)) end})

  defp federation(["v1", "state_ids", room]),
    do: server(%{"GET" => fn conn, caller -> Server.state_ids(caller, room, query(conn)) end})

  defp federation(["v1", "event", event_id]),
    do: server(%{"GET" => fn _, caller -> Server.event(caller, event_id) end})

  defp federation(["v1", "backfill", room]) do
    server(%{
      "GET" => fn conn, caller ->
        Server.backfill(caller, room, query(conn), query_list(conn, "v"))
      end
    })
  end

  defp federation(["v1", "get_missing_events", room]),
    do:
      server(%{
        "POST" => fn conn, caller -> Server.get_missing_events(caller, room, body(conn)) end
      })

  defp federation(["v1", "user", "keys", "query"]),
    do: server(%{"POST" => fn conn, caller -> Server.user_keys_query(caller, body(conn)) end})

  defp federation(["v1", "user", "keys", "claim"]),
    do: server(%{"POST" => fn conn, caller -> Server.user_keys_claim(caller, body(conn)) end})

  defp federation(_), do: nil

  # `ver=10&ver=11`: a key that repeats
  defp query_list(conn, name),
    do: for({^name, v} <- URI.query_decoder(conn.query_string), do: v)

  defp versions(conn), do: query_list(conn, "ver")

  defp server(methods), do: {:server, methods}

  defp client(["versions"]), do: get(fn _, _ -> Client.versions() end)
  defp client(["v1", "auth_metadata"]), do: get(fn _, _ -> Client.auth_metadata() end)

  defp client(["v3", "login"]), do: get(fn _, _ -> Client.login_flows() end)

  # no token of sukhi's: accounts are made there; an application service's `as_token` makes its own
  defp client(["v3", "register"]),
    do:
      {:public, %{"POST" => fn conn, _ -> SukhiMatrix.AppService.register(conn, body(conn)) end}}

  defp client(["v1", "appservice", id, "ping"]),
    do: {:user, %{"POST" => fn conn, who -> SukhiMatrix.AppService.ping(who, id, body(conn)) end}}

  defp client(["v1", "rooms", room, "threads"]),
    do: {:user, %{"GET" => fn conn, who -> Client.Relations.threads(who, room, query(conn)) end}}

  defp client(["v1", "rooms", room, "relations", event_id | rest]) when length(rest) <= 2 do
    {rel_type, event_type} =
      case rest do
        [] -> {nil, nil}
        [rel] -> {rel, nil}
        [rel, type] -> {rel, type}
      end

    {:user,
     %{
       "GET" => fn conn, who ->
         Client.Relations.relations(who, room, event_id, rel_type, event_type, query(conn))
       end
     }}
  end

  # not standard (unstable): the topics of a room (docs/MIGRATION.md, "Topics")
  defp client(["unstable", "org.sukhi.topics", "rooms", room, "topics"]),
    do: {:user, %{"GET" => fn conn, who -> Client.Topics.list(who, room, query(conn)) end}}

  defp client(["unstable", "org.sukhi.topics", "rooms", room, "topics", root]),
    do: {:user, %{"GET" => fn _, who -> Client.Topics.get(who, room, root) end}}

  defp client(["v3" | rest]), do: user(rest)
  defp client(["v1", "media" | rest]), do: media(rest)
  defp client(_), do: nil

  defp user(["account", "whoami"]), do: {:user, %{"GET" => fn _, who -> Client.whoami(who) end}}
  defp user(["capabilities"]), do: {:user, %{"GET" => fn _, who -> Client.capabilities(who) end}}
  defp user(["sync"]), do: {:user, %{"GET" => fn conn, who -> Client.sync(who, query(conn)) end}}
  defp user(["joined_rooms"]), do: {:user, %{"GET" => fn _, who -> Client.joined_rooms(who) end}}

  defp user(["createRoom"]),
    do: {:user, %{"POST" => fn conn, who -> Client.create_room(who, body(conn)) end}}

  defp user(["join", room]),
    do:
      {:user,
       %{"POST" => fn conn, who -> Client.join(who, room, query_list(conn, "server_name")) end}}

  defp user(["user", user_id, "filter"]),
    do: {:user, %{"POST" => fn conn, who -> Client.put_filter(who, user_id, body(conn)) end}}

  defp user(["user", user_id, "filter", filter_id]),
    do: {:user, %{"GET" => fn _, who -> Client.get_filter(who, user_id, filter_id) end}}

  defp user(["user", user_id, "account_data", type]), do: account_data(user_id, "", type)

  defp user(["user", user_id, "rooms", room, "account_data", type]),
    do: account_data(user_id, room, type)

  defp user(["pushrules"]),
    do: {:user, %{"GET" => fn _, who -> AccountData.push_rules(who, nil) end}}

  defp user(["pushrules", scope]),
    do: {:user, %{"GET" => fn _, who -> AccountData.push_rules(who, scope) end}}

  defp user(["pushrules", scope, kind, rule_id]) do
    {:user,
     %{
       "GET" => fn _, who -> AccountData.get_rule(who, scope, kind, rule_id) end,
       "PUT" => fn conn, who ->
         AccountData.put_rule(who, scope, kind, rule_id, body(conn), query(conn))
       end,
       "DELETE" => fn _, who -> AccountData.delete_rule(who, scope, kind, rule_id) end
     }}
  end

  defp user(["pushrules", scope, kind, rule_id, field]) when field in ["enabled", "actions"] do
    {:user,
     %{
       "GET" => fn _, who -> AccountData.get_rule(who, scope, kind, rule_id, field) end,
       "PUT" => fn conn, who ->
         AccountData.set_rule(who, scope, kind, rule_id, field, body(conn))
       end
     }}
  end

  defp user(["profile", user_id]),
    do: {:user, %{"GET" => fn _, who -> Profile.get(who, user_id) end}}

  defp user(["profile", user_id, field]) do
    {:user,
     %{
       "GET" => fn _, who -> Profile.get(who, user_id, field) end,
       "PUT" => fn conn, who -> Profile.put(who, user_id, field, body(conn)) end
     }}
  end

  defp user(["devices"]), do: {:user, %{"GET" => fn _, who -> Devices.list(who) end}}

  defp user(["devices", device_id]) do
    {:user,
     %{
       "GET" => fn _, who -> Devices.get(who, device_id) end,
       "PUT" => fn conn, who -> Devices.put(who, device_id, body(conn)) end,
       "DELETE" => fn _, who -> Devices.delete(who, device_id) end
     }}
  end

  defp user(["delete_devices"]),
    do: {:user, %{"POST" => fn conn, who -> Devices.delete_many(who, body(conn)) end}}

  defp user(["keys", "upload"]),
    do: {:user, %{"POST" => fn conn, who -> Keys.upload(who, body(conn)) end}}

  defp user(["keys", "query"]),
    do: {:user, %{"POST" => fn conn, who -> Keys.query(who, body(conn)) end}}

  defp user(["keys", "claim"]),
    do: {:user, %{"POST" => fn conn, who -> Keys.claim(who, body(conn)) end}}

  defp user(["keys", "changes"]),
    do: {:user, %{"GET" => fn conn, who -> Keys.changes(who, query(conn)) end}}

  defp user(["keys", "device_signing", "upload"]),
    do: {:user, %{"POST" => fn conn, who -> Keys.upload_cross_signing(who, body(conn)) end}}

  defp user(["keys", "signatures", "upload"]),
    do: {:user, %{"POST" => fn conn, who -> Keys.upload_signatures(who, body(conn)) end}}

  defp user(["sendToDevice", type, txn]),
    do: {:user, %{"PUT" => fn conn, who -> Keys.send_to_device(who, type, txn, body(conn)) end}}

  defp user(["directory", "room", room_alias]) do
    {:user,
     %{
       "GET" => fn _, who -> Directory.resolve(who, room_alias) end,
       "PUT" => fn conn, who -> Directory.put_alias(who, room_alias, body(conn)) end,
       "DELETE" => fn _, who -> Directory.delete_alias(who, room_alias) end
     }}
  end

  defp user(["directory", "list", "room", room]) do
    {:user,
     %{
       "GET" => fn _, who -> Directory.visibility(who, room) end,
       "PUT" => fn conn, who -> Directory.set_visibility(who, room, body(conn)) end
     }}
  end

  defp user(["publicRooms"]) do
    {:user,
     %{
       "GET" => fn conn, who -> Directory.public_rooms(who, query(conn)) end,
       "POST" => fn conn, who ->
         Directory.public_rooms(who, Map.merge(body(conn), Map.take(query(conn), ["server"])))
       end
     }}
  end

  defp user(["rooms", room | rest]), do: room(room, rest)
  defp user(_), do: nil

  # A thumbnail is the file itself (`SukhiMatrix.Client.Media`).
  defp media(["config"]), do: {:user, %{"GET" => fn _, who -> Media.config(who) end}}

  defp media([how, server, media_id | file_name])
       when how in ["download", "thumbnail"] and length(file_name) <= 1 do
    {:user,
     %{
       "GET" => fn conn, who ->
         Media.download(conn, who, server, media_id, List.first(file_name))
       end
     }}
  end

  defp media(_), do: nil

  defp account_data(user_id, room, type) do
    {:user,
     %{
       "GET" => fn _, who -> AccountData.get(who, user_id, room, type) end,
       "PUT" => fn conn, who -> AccountData.put(who, user_id, room, type, body(conn)) end
     }}
  end

  defp room(room, ["join"]),
    do:
      {:user,
       %{"POST" => fn conn, who -> Client.join(who, room, query_list(conn, "server_name")) end}}

  defp room(room, ["leave"]), do: {:user, %{"POST" => fn _, who -> Client.leave(who, room) end}}

  defp room(room, ["invite"]),
    do: {:user, %{"POST" => fn conn, who -> Client.invite(who, room, body(conn)) end}}

  defp room(room, ["send", type, txn]),
    do:
      {:user, %{"PUT" => fn conn, who -> Client.send_event(who, room, type, txn, body(conn)) end}}

  defp room(room, ["redact", event_id, txn]),
    do:
      {:user, %{"PUT" => fn conn, who -> Client.redact(who, room, event_id, txn, body(conn)) end}}

  defp room(room, ["state"]), do: {:user, %{"GET" => fn _, who -> Client.state(who, room) end}}
  defp room(room, ["state", type]), do: state(room, type, "")
  defp room(room, ["state", type, key]), do: state(room, type, key)

  defp room(room, ["members"]),
    do: {:user, %{"GET" => fn _, who -> Client.members(who, room) end}}

  defp room(room, ["joined_members"]),
    do: {:user, %{"GET" => fn _, who -> Client.joined_members(who, room) end}}

  defp room(room, ["messages"]),
    do: {:user, %{"GET" => fn conn, who -> Client.messages(who, room, query(conn)) end}}

  defp room(room, ["aliases"]),
    do: {:user, %{"GET" => fn _, who -> Directory.aliases(who, room) end}}

  defp room(room, ["typing", user_id]),
    do: {:user, %{"PUT" => fn conn, who -> Ephemeral.typing(who, room, user_id, body(conn)) end}}

  defp room(room, ["receipt", type, event_id]),
    do:
      {:user,
       %{"POST" => fn conn, who -> Ephemeral.receipt(who, room, type, event_id, body(conn)) end}}

  defp room(room, ["read_markers"]),
    do: {:user, %{"POST" => fn conn, who -> Ephemeral.read_markers(who, room, body(conn)) end}}

  defp room(_room, _), do: nil

  defp state(room, type, key) do
    {:user,
     %{
       "GET" => fn _, who -> Client.state_event(who, room, type, key) end,
       "PUT" => fn conn, who -> Client.put_state(who, room, type, key, body(conn)) end
     }}
  end

  defp get(endpoint), do: {:public, %{"GET" => endpoint}}

  # `SukhiMatrix.Web` has parsed a JSON body already; a body that is not a JSON
  # object arrives under "_json", and is no event content.
  defp body(%Plug.Conn{body_params: %{"_json" => _}}), do: %{}

  defp body(%Plug.Conn{body_params: params}) when is_map(params) and not is_struct(params),
    do: params

  defp body(_conn), do: %{}

  defp query(conn), do: fetch_query_params(conn).query_params

  # What `Federation.Auth` checks: the path and query as they came, and the
  # body of a PUT or POST (a body that is not an object was refused as no body).
  defp federation_request(conn) do
    uri =
      case conn.query_string do
        "" -> conn.request_path
        qs -> conn.request_path <> "?" <> qs
      end

    body = if conn.method in ["PUT", "POST"], do: body(conn), else: :none

    %{
      method: conn.method,
      uri: uri,
      authorization: List.first(get_req_header(conn, "authorization")),
      body: body
    }
  end

  defp keys(_conn, _), do: {200, ServerKeys.document()}

  defp version(_conn, _) do
    {200,
     %{
       "server" => %{
         "name" => "sukhi-matrix",
         "version" => to_string(Application.spec(:sukhi_matrix, :vsn))
       }
     }}
  end

  defp well_known_server(_conn, _) do
    {200, %{"m.server" => SukhiMatrix.federation_address()},
     [{"cache-control", "max-age=3600, public"}]}
  end

  # A web client (Element) reads this from another origin, so it must be
  # allowed to: the spec asks for CORS on it.
  defp well_known_client(_conn, _) do
    {200, %{"m.homeserver" => %{"base_url" => SukhiMatrix.client_base_url()}},
     [{"access-control-allow-origin", "*"}, {"cache-control", "max-age=3600, public"}]}
  end

  defp reply(conn, {status, body}), do: reply(conn, {status, body, []})

  defp reply(conn, {status, body, headers}) do
    headers
    |> Enum.reduce(conn, fn {k, v}, conn -> put_resp_header(conn, k, v) end)
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(body))
  end

  @doc "404 `M_UNRECOGNIZED`: the endpoint is not one this server implements."
  @spec unrecognized(Plug.Conn.t()) :: Plug.Conn.t()
  def unrecognized(conn) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(404, @unrecognized)
  end

  defp wrong_method(conn) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(405, @unrecognized)
  end
end
