# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Client do
  @moduledoc """
  The Client-Server API endpoints (stage 2e): what a Matrix client needs to
  make rooms, join them, talk in them and follow them. `SukhiMatrix.Plug`
  routes here after `SukhiMatrix.Auth` has said who is calling;
  each function answers `{status, body}`.

  Whether an event may enter a room is never decided here: the room's process
  decides (`SukhiMatrix.Room`, through `SukhiMatrix.Rules`). What
  is decided here is what the API itself asks: that a user acts as
  themselves and reads only rooms they are joined to. Joining and
  inviting across servers is `SukhiMatrix.Federation.Membership`.

  Stream tokens (`since`, `next_batch`, `from`, `prev_batch`) are UUIDv7s from
  the clock that names the stored records, which sort by the time they were
  stored. A `/sync` answers with what lies between its `since` and its
  `next_batch`, and `next_batch` is a place nothing can still be written
  before (`SukhiMatrix.Repo.horizon/0`).
  """

  alias SukhiMatrix.{History, Limits, Notifications, Repo, Room, Store, Wake}
  alias SukhiMatrix.Federation.{Backfill, Membership, Query, Self}
  alias SukhiMatrix.Auth
  alias SukhiMatrix.Auth.Issuer
  alias SukhiMatrix.Client.{AccountData, Directory, Ephemeral, Keys, Profile}
  alias SukhiMatrix.Room.Events
  alias SukhiMatrix.Store.Filters

  @type reply :: {pos_integer(), map()}

  # The spec versions a client may hold us to. Clients check for the old ones
  # by name (matrix-js-sdk wants v1.1), so all are listed; v1.15 is the one
  # that brought the OAuth 2.0 API, which is how a client signs in here.
  @versions for n <- 1..15, do: "v1.#{n}"

  @sync_timeline 20
  @sync_batch 200
  @max_wait_ms 30_000
  @max_messages 100

  # Kept for an invited user: enough to show the invite (spec, "Stripped state").
  @invite_state ~w(m.room.create m.room.join_rules m.room.name m.room.avatar m.room.canonical_alias m.room.encryption)

  # ── no user needed ──────────────────────────────────────────────────────

  @spec versions() :: reply()
  def versions, do: {200, %{"versions" => @versions, "unstable_features" => %{}}}

  @doc """
  Where to sign in (Client-Server API, `GET /_matrix/client/v1/auth_metadata`):
  sukhi's own discovery document, less what is only between sukhi and us.
  """
  @spec auth_metadata() :: reply()
  def auth_metadata do
    case Issuer.metadata() do
      {:ok, metadata} ->
        {200, Map.reject(metadata, fn {k, _} -> String.starts_with?(k, "introspection_") end)}

      {:error, _} ->
        error(503, "M_UNKNOWN", "Sign-in cannot be reached right now")
    end
  end

  # Signing in is OAuth's (`auth_metadata/0`); a client that asks the old
  # way is told there is nothing to sign in with here.
  @spec login_flows() :: reply()
  def login_flows, do: {200, %{"flows" => []}}

  # ── who, and what this server does ──────────────────────────────────────

  @spec whoami(Auth.t()) :: reply()
  def whoami(%Auth{} = who),
    do: {200, %{"user_id" => who.user_id, "device_id" => who.device_id, "is_guest" => false}}

  @spec capabilities(Auth.t()) :: reply()
  def capabilities(%Auth{}) do
    {200,
     %{
       "capabilities" => %{
         "m.room_versions" => %{
           "default" => Events.default_version(),
           "available" => Map.new(Events.versions(), &{&1, "stable"})
         },
         "m.change_password" => %{"enabled" => false},
         "m.set_displayname" => %{"enabled" => false},
         "m.set_avatar_url" => %{"enabled" => false},
         "m.3pid_changes" => %{"enabled" => false}
       }
     }}
  end

  # Filters are kept, and /sync reads one thing from them
  # (`unread_thread_notifications`); every /sync answers in full otherwise.
  @spec put_filter(Auth.t(), String.t(), map()) :: reply()
  def put_filter(who, user_id, filter \\ %{})

  def put_filter(%Auth{} = who, user_id, filter) do
    cond do
      user_id != who.user_id ->
        forbidden("Not your filter")

      not Limits.fits?(filter, :filter_bytes) ->
        error(413, "M_TOO_LARGE", "The filter is too large")

      true ->
        case Filters.put(who.user_id, filter) do
          {:ok, id} -> {200, %{"filter_id" => id}}
          {:error, :full} -> error(400, "M_RESOURCE_LIMIT_EXCEEDED", "Too many filters")
        end
    end
  end

  @spec get_filter(Auth.t(), String.t(), String.t()) :: reply()
  def get_filter(%Auth{} = who, user_id, filter_id) do
    cond do
      user_id != who.user_id -> forbidden("Not your filter")
      filter = Filters.get(user_id, filter_id) -> {200, filter}
      true -> error(404, "M_NOT_FOUND", "No such filter")
    end
  end

  # `filter` of /sync: the JSON itself, or the ID of one posted. Does it ask
  # for per-thread counts (`unread_thread_notifications` on a room filter)?
  defp thread_counts?(%Auth{user_id: user}, filter) do
    filter =
      case filter do
        "{" <> _ ->
          case JSON.decode(filter) do
            {:ok, %{} = f} -> f
            _ -> %{}
          end

        id when is_binary(id) ->
          Filters.get(user, id) || %{}

        _ ->
          %{}
      end

    room = if is_map(filter["room"]), do: filter["room"], else: %{}

    Enum.any?(["timeline", "state", "ephemeral", "account_data"], fn key ->
      is_map(room[key]) and room[key]["unread_thread_notifications"] == true
    end)
  end

  # ── rooms: making, joining, leaving ─────────────────────────────────────

  @spec create_room(Auth.t(), map()) :: reply()
  def create_room(%Auth{} = who, body) do
    with :ok <- room_quota(who),
         {:ok, all_invites} <- user_ids(body["invite"] || []),
         :ok <- invite_count(all_invites),
         invite = Enum.filter(all_invites, &Self.local_user?/1),
         remote = all_invites -- invite,
         :ok <- string_or_nil(body["name"], "name"),
         :ok <- string_or_nil(body["topic"], "topic"),
         :ok <- string_or_nil(body["room_version"], "room_version"),
         {:ok, room_alias} <- Directory.new_alias(body["room_alias_name"]),
         :ok <- Directory.not_exclusive(who, room_alias) do
      opts = [
        version: body["room_version"] || Events.default_version(),
        preset: preset(body),
        name: body["name"],
        topic: body["topic"],
        invite: invite,
        alias: room_alias,
        creator_profile: Profile.own(who)
      ]

      case Room.create(who.user_id, opts) do
        {:ok, room_id} ->
          _ = Directory.name_new_room(room_alias, room_id, who.user_id)
          :ok = Directory.list_new_room(room_id, body["visibility"] == "public")

          # the others are asked once the room is there; one that refuses is not an error of the room
          for target <- remote,
              do: Membership.invite(Self.default(), who.user_id, room_id, target)

          {200, %{"room_id" => room_id}}

        {:error, :unsupported_version} ->
          error(400, "M_UNSUPPORTED_ROOM_VERSION", "Unsupported room version")

        {:error, :too_large} ->
          error(413, "M_TOO_LARGE", "The room's name, topic or profile is too large")

        {:error, _} ->
          error(500, "M_UNKNOWN", "The room could not be made")
      end
    end
  end

  # private_chat unless asked otherwise; a public room may be joined by anyone.
  defp preset(%{"preset" => "public_chat"}), do: "public_chat"
  defp preset(%{"preset" => p}) when is_binary(p), do: "private_chat"
  defp preset(%{"visibility" => "public"}), do: "public_chat"
  defp preset(_), do: "private_chat"

  @doc """
  `POST /join/{roomIdOrAlias}`. A room one of our users is in is joined here;
  any other is joined through the servers the caller gave (`server_name`),
  the one that invited the user, and the room's own (`SukhiMatrix.Federation.Membership`).
  An alias of another server is asked of that server.
  """
  @spec join(Auth.t(), String.t(), [String.t()]) :: reply()
  def join(who, room_or_alias, servers \\ [])

  def join(%Auth{} = who, "!" <> _ = room_id, servers) do
    if resident?(room_id) do
      with {:ok, _} <- submit(room_id, member(who, who.user_id, "join")),
           do: {200, %{"room_id" => room_id}}
    else
      join_remote(
        who,
        room_id,
        servers ++ invited_by(who.user_id, room_id) ++ [Self.domain(room_id)]
      )
    end
  end

  def join(%Auth{} = who, "#" <> _ = room_alias, servers) do
    case Self.domain(room_alias) do
      nil ->
        error(400, "M_INVALID_PARAM", "Not a room alias")

      domain ->
        if Self.hosts?(domain) do
          with {:ok, room_id} <- Directory.room_of(room_alias), do: join(who, room_id, servers)
        else
          case Query.directory(Self.default(), room_alias) do
            {:ok, room_id, via} -> join(who, room_id, servers ++ via)
            {:error, :not_found} -> error(404, "M_NOT_FOUND", "No room has that alias")
            {:error, _} -> error(502, "M_UNKNOWN", "#{domain} could not be reached")
          end
        end
    end
  end

  def join(%Auth{}, _, _), do: error(400, "M_INVALID_PARAM", "Not a room ID or alias")

  # one of our users is joined: the room is ours to write in
  defp resident?(room_id),
    do: Store.room(room_id) != nil and Enum.any?(Store.joined_users(room_id), &Self.local_user?/1)

  # the servers of whoever invited the user, for a room we only know by its invite
  defp invited_by(user_id, room_id) do
    case Store.state(room_id)[{"m.room.member", user_id}] do
      %{"content" => %{"membership" => "invite"}, "sender" => sender} ->
        List.wrap(Self.domain(sender))

      _ ->
        []
    end
  end

  defp join_remote(who, room_id, servers) do
    case Membership.join(Self.default(), who.user_id, room_id, servers, Profile.own(who)) do
      {:ok, _} ->
        {200, %{"room_id" => room_id}}

      {:error, :no_servers} ->
        error(404, "M_NOT_FOUND", "No server to join the room through")

      {:error, {:status, status, %{"errcode" => code, "error" => message}}}
      when status in 400..499 ->
        error(403, code, message)

      {:error, {:status, _, _}} ->
        error(502, "M_UNKNOWN", "The room's server refused")

      {:error, _} ->
        error(502, "M_UNKNOWN", "The room could not be joined")
    end
  end

  @spec leave(Auth.t(), String.t()) :: reply()
  def leave(%Auth{} = who, room_id) do
    if resident?(room_id) do
      with {:ok, _} <- submit(room_id, member(who, who.user_id, "leave")), do: {200, %{}}
    else
      leave_remote(who, room_id)
    end
  end

  # an invite we turn down, for a room we are not in
  defp leave_remote(who, room_id) do
    case invited_by(who.user_id, room_id) do
      [server | _] ->
        case Membership.leave(Self.default(), who.user_id, room_id, server) do
          {:ok, _} -> {200, %{}}
          {:error, _} -> error(502, "M_UNKNOWN", "#{server} could not be reached")
        end

      [] ->
        error(404, "M_NOT_FOUND", "Unknown room")
    end
  end

  @spec invite(Auth.t(), String.t(), map()) :: reply()
  def invite(%Auth{} = who, room_id, %{"user_id" => "@" <> _ = target}) do
    cond do
      Self.local_user?(target) ->
        # a user of an application service's that we do not know is asked of it
        _ = SukhiMatrix.AppService.ensure_user(target)

        with {:ok, _} <- submit(room_id, member(who, target, "invite")), do: {200, %{}}

      # a name of ours that no account can have
      Self.hosts?(Self.domain(target)) ->
        forbidden("No such user here")

      true ->
        invite_remote(who, room_id, target)
    end
  end

  def invite(%Auth{}, _room_id, _body), do: error(400, "M_INVALID_PARAM", "user_id is required")

  defp invite_remote(who, room_id, target) do
    with :ok <- joined?(who, room_id) do
      case Membership.invite(Self.default(), who.user_id, room_id, target) do
        {:ok, _} -> {200, %{}}
        other -> submit_result(other)
      end
    end
  end

  defp joined?(who, room_id) do
    case joined_state(who, room_id) do
      {:ok, _} -> :ok
      reply -> reply
    end
  end

  @spec joined_rooms(Auth.t()) :: reply()
  def joined_rooms(%Auth{} = who), do: {200, %{"joined_rooms" => Store.joined_rooms(who.user_id)}}

  # ── sending ─────────────────────────────────────────────────────────────

  @spec send_event(Auth.t(), String.t(), String.t(), String.t(), map()) :: reply()
  def send_event(%Auth{} = who, room_id, type, txn_id, content) do
    fields = %{
      "type" => type,
      "sender" => who.user_id,
      "content" => content,
      "txn" => txn(who, txn_id)
    }

    with {:ok, event_id} <- submit(room_id, fields), do: {200, %{"event_id" => event_id}}
  end

  # `join_authorised_via_users_server` is the server's to write: it says this
  # server has checked the room's `allow` conditions, and the event is signed
  # with our key. From a client it would let anyone into a restricted room.
  # We check no `allow` conditions yet, so nothing writes it.
  @spec put_state(Auth.t(), String.t(), String.t(), String.t(), map()) :: reply()
  def put_state(%Auth{}, _room_id, "m.room.member", _state_key, %{
        "join_authorised_via_users_server" => _
      }),
      do: forbidden("join_authorised_via_users_server is not a client's to set")

  # an invite of someone of another server is asked of that server, not just written
  def put_state(%Auth{} = who, room_id, "m.room.member", target, %{"membership" => "invite"})
      when is_binary(target) do
    if Self.local_user?(target),
      do: set_state(who, room_id, "m.room.member", target, %{"membership" => "invite"}),
      else: invite(who, room_id, %{"user_id" => target})
  end

  def put_state(%Auth{} = who, room_id, type, state_key, content) do
    with :ok <- state_allowed(room_id, type, state_key, content),
         do: set_state(who, room_id, type, state_key, content)
  end

  # What the API asks of a state event, beyond the room's rules.
  defp state_allowed(room_id, "m.room.canonical_alias", "", content),
    do: Directory.check_canonical(room_id, content)

  defp state_allowed(_room_id, _type, _state_key, _content), do: :ok

  defp set_state(who, room_id, type, state_key, content) do
    fields = %{
      "type" => type,
      "sender" => who.user_id,
      "content" => content,
      "state_key" => state_key
    }

    with {:ok, event_id} <- submit(room_id, fields), do: {200, %{"event_id" => event_id}}
  end

  # The event to take out goes in `content.redacts` (room version 11 on) and,
  # for version 10, at the top as well, where that version reads it.
  @spec redact(Auth.t(), String.t(), String.t(), String.t(), map()) :: reply()
  def redact(%Auth{} = who, room_id, event_id, txn_id, body) do
    content =
      case body["reason"] do
        reason when is_binary(reason) -> %{"redacts" => event_id, "reason" => reason}
        _ -> %{"redacts" => event_id}
      end

    fields = %{
      "type" => "m.room.redaction",
      "sender" => who.user_id,
      "content" => content,
      "txn" => txn(who, txn_id)
    }

    fields =
      case Store.room(room_id) do
        %{version: "10"} -> Map.put(fields, "redacts", event_id)
        _ -> fields
      end

    with {:ok, id} <- submit(room_id, fields), do: {200, %{"event_id" => id}}
  end

  defp txn(%Auth{device_id: device}, txn_id), do: device <> "/" <> txn_id

  defp member(%Auth{} = who, target, membership) do
    content =
      if target == who.user_id and membership == "join",
        do: Map.put(Profile.own(who), "membership", membership),
        else: %{"membership" => membership}

    %{
      "type" => "m.room.member",
      "sender" => who.user_id,
      "state_key" => target,
      "content" => content
    }
  end

  defp submit(room_id, fields) do
    case Room.submit(room_id, fields) do
      {:ok, event_id} -> {:ok, event_id}
      {:error, :not_found} -> error(404, "M_NOT_FOUND", "Unknown room")
      {:error, :forbidden} -> forbidden("The room's rules do not allow this event")
      {:error, :too_large} -> error(413, "M_TOO_LARGE", "The event is too large")
      {:error, {:remote_refused, status, body}} -> remote_refused(status, body)
      {:error, _} -> error(500, "M_UNKNOWN", "The event could not be made")
    end
  end

  defp submit_result({:error, :not_found}), do: error(404, "M_NOT_FOUND", "Unknown room")

  defp submit_result({:error, :forbidden}),
    do: forbidden("The room's rules do not allow this event")

  defp submit_result({:error, {:remote_refused, status, body}}), do: remote_refused(status, body)

  defp submit_result({:error, _}),
    do: error(502, "M_UNKNOWN", "The other server could not be reached")

  defp remote_refused(status, body) when status in 400..499,
    do: error(403, "M_FORBIDDEN", "The other server refused: #{inspect(body["error"])}")

  defp remote_refused(_status, _body),
    do: error(502, "M_UNKNOWN", "The other server could not be reached")

  # ── reading a room ──────────────────────────────────────────────────────

  @spec state(Auth.t(), String.t()) :: reply()
  def state(%Auth{} = who, room_id) do
    with {:ok, state} <- joined_state(who, room_id),
         do: {200, state |> Map.values() |> Enum.map(&client_event/1)}
  end

  @spec state_event(Auth.t(), String.t(), String.t(), String.t()) :: reply()
  def state_event(%Auth{} = who, room_id, type, state_key) do
    with {:ok, state} <- joined_state(who, room_id) do
      case state[{type, state_key}] do
        %{"content" => content} -> {200, content}
        nil -> error(404, "M_NOT_FOUND", "No such state")
      end
    end
  end

  @spec members(Auth.t(), String.t()) :: reply()
  def members(%Auth{} = who, room_id) do
    with {:ok, state} <- joined_state(who, room_id) do
      {200, %{"chunk" => for({{"m.room.member", _}, pdu} <- state, do: client_event(pdu))}}
    end
  end

  @spec joined_members(Auth.t(), String.t()) :: reply()
  def joined_members(%Auth{} = who, room_id) do
    with {:ok, state} <- joined_state(who, room_id) do
      joined =
        for {{"m.room.member", user}, %{"content" => %{"membership" => "join"} = c}} <- state,
            into: %{},
            do: {user, %{"display_name" => c["displayname"], "avatar_url" => c["avatar_url"]}}

      {200, %{"joined" => joined}}
    end
  end

  @doc """
  `GET /rooms/{roomId}/messages`: the room's events from `from`, backwards
  (`dir=b`, the default) or forwards.
  """
  @spec messages(Auth.t(), String.t(), map()) :: reply()
  def messages(%Auth{} = who, room_id, query) do
    with {:ok, state} <- joined_state(who, room_id),
         {:ok, limit} <- limit(query["limit"]),
         {:ok, dir} <- dir(query["dir"]),
         {:ok, from} <- page_token(query["from"], dir, room_id) do
      case {dir, from} do
        {"b", {:history, depth}} ->
          history_page(who, room_id, state, depth, limit)

        {"f", {:history, _}} ->
          error(400, "M_INVALID_PARAM", "History cannot be read forwards")

        {_, {:id, from}} ->
          stream_page(who, room_id, from, limit, dir)
      end
    end
  end

  defp stream_page(who, room_id, from, limit, dir) do
    chunk =
      case dir do
        "b" -> Store.events_before(room_id, from, limit)
        "f" -> Store.events_after([room_id], from, limit)
      end

    seen = History.visible(chunk, room_id, who.user_id)

    body = %{
      "chunk" => SukhiMatrix.Relations.render(seen, room_id, who),
      "start" => from || start_of(chunk)
    }

    body =
      cond do
        length(chunk) == limit -> Map.put(body, "end", List.last(chunk).id)
        dir == "b" -> older_token(body, room_id)
        true -> body
      end

    {200, body}
  end

  # The stream ends at the oldest event we keep; if that is not the room's
  # first event, older ones may be asked of other servers (`d<depth>`).
  defp older_token(body, room_id) do
    case Store.timeline_min_depth(room_id) do
      depth when is_integer(depth) and depth > 1 -> Map.put(body, "end", "d#{depth}")
      _ -> body
    end
  end

  # Events before the stream, by depth: what we hold as history, and, if that
  # is short, what the room's other servers give (`SukhiMatrix.Federation.Backfill`).
  # They are read as the room's visibility is now: shared or world readable,
  # since an event before we joined belongs to no membership of the user's.
  defp history_page(who, room_id, state, depth, limit) do
    if visibility(state) in ["shared", "world_readable"] do
      records = Store.history_before(room_id, depth, limit)

      records =
        if length(records) < limit do
          _ = Backfill.run(Self.default(), room_id, limit)
          Store.history_before(room_id, depth, limit)
        else
          records
        end

      body = %{
        "chunk" => SukhiMatrix.Relations.render(records, room_id, who),
        "start" => "d#{depth}"
      }

      case records do
        [] ->
          {200, body}

        _ ->
          oldest = records |> List.last() |> Map.fetch!(:depth)
          {200, if(oldest > 1, do: Map.put(body, "end", "d#{oldest}"), else: body)}
      end
    else
      {200, %{"chunk" => [], "start" => "d#{depth}"}}
    end
  end

  defp visibility(state),
    do:
      get_in(state, [{"m.room.history_visibility", ""}, "content", "history_visibility"]) ||
        "shared"

  # `d<depth>` names the place below the stream; any other is a record ID
  # An extension of the spec, for an application service that was away:
  # `dir=f&from=$event_id` reads forwards from after that event of the room.
  defp page_token("$" <> _ = event_id, "f", room_id) do
    case Store.event(event_id) do
      %{room_id: ^room_id, kind: "timeline", id: id} ->
        {:ok, {:id, id}}

      %{room_id: ^room_id, kind: "history"} ->
        error(400, "M_INVALID_PARAM", "History cannot be read forwards")

      _ ->
        error(404, "M_NOT_FOUND", "No such event in this room")
    end
  end

  defp page_token(t, _dir, _room_id), do: page_token(t)

  defp page_token("d" <> depth) when depth != "" do
    case Integer.parse(depth) do
      {n, ""} when n > 0 -> {:ok, {:history, n}}
      # a record ID that begins with d
      _ -> page_id("d" <> depth)
    end
  end

  defp page_token(t), do: page_id(t)

  defp page_id(t) do
    with {:ok, id} <- token(t), do: {:ok, {:id, id}}
  end

  # A first page has no `from`: its start is where the page begins, so
  # reading forwards from it gives what came after.
  defp start_of([first | _]), do: first.id
  defp start_of([]), do: ""

  defp joined_state(%Auth{user_id: user}, room_id) do
    case Room.state(room_id) do
      {:ok, state} ->
        case state[{"m.room.member", user}] do
          %{"content" => %{"membership" => "join"}} -> {:ok, state}
          _ -> forbidden("You are not joined to this room")
        end

      {:error, :not_found} ->
        error(404, "M_NOT_FOUND", "Unknown room")
    end
  end

  defp dir(nil), do: {:ok, "b"}
  defp dir(d) when d in ["b", "f"], do: {:ok, d}
  defp dir(_), do: error(400, "M_INVALID_PARAM", "dir must be b or f")

  defp limit(nil), do: {:ok, 10}

  defp limit(n) do
    case Integer.parse(n) do
      {n, ""} when n > 0 -> {:ok, min(n, @max_messages)}
      _ -> error(400, "M_INVALID_PARAM", "limit must be a positive number")
    end
  end

  # ── /sync ───────────────────────────────────────────────────────────────

  @doc """
  `GET /sync`. With no `since`: every room the user is joined to (its state,
  and its newest events) and every invite. With `since`: what came after it.
  If nothing has, it waits up to `timeout` milliseconds (at most 30 s) for a
  room to ring (`SukhiMatrix.Wake`), then looks once more.

  Account data comes with it, the account's and each joined room's
  (`SukhiMatrix.Client.AccountData`), and what end-to-end encryption
  needs: to-device messages, whose devices changed, and the device's
  one-time keys left (`SukhiMatrix.Client.Keys.for_sync/2`), and each
  joined room's typing and receipts as its `ephemeral` events
  (`SukhiMatrix.Client.Ephemeral.for_sync/3`). Each joined room that is in the
  answer has how much of it is unread (`SukhiMatrix.Notifications`), counted up
  to `next_batch`. Filters are not applied
  yet, nor presence: that part comes back empty.
  """
  @spec sync(Auth.t(), map()) :: reply()
  def sync(%Auth{} = who, query) do
    with {:ok, since} <- token(query["since"]),
         {:ok, timeout} <- timeout(query["timeout"]) do
      opts = [thread_counts: thread_counts?(who, query["filter"])]

      if since == nil do
        {200, initial_sync(who, opts)}
      else
        Wake.listen(who.user_id)

        try do
          case incremental_sync(who, since, opts) do
            {:empty, _body} when timeout > 0 ->
              Wake.wait(timeout)
              {_, body} = incremental_sync(who, since, opts)
              {200, body}

            {_, body} ->
              {200, body}
          end
        after
          Wake.stop(who.user_id)
        end
      end
    end
  end

  defp timeout(nil), do: {:ok, 0}

  defp timeout(t) do
    case Integer.parse(t) do
      {n, ""} when n >= 0 -> {:ok, min(n, @max_wait_ms)}
      _ -> error(400, "M_INVALID_PARAM", "timeout must be a number of milliseconds")
    end
  end

  # `next` is taken before anything is read, so whatever is written from then
  # on is past it, and comes with the next sync.
  defp initial_sync(who, opts) do
    next = Repo.horizon()
    memberships = Store.memberships(who.user_id)

    timelines =
      for {room_id, "join", _} <- memberships do
        events = room_id |> Store.events_before(next, @sync_timeline + 1) |> Enum.reverse()
        {limited, timeline} = trim(events)
        {room_id, {limited, History.visible(timeline, room_id, who.user_id)}}
      end

    {global, room_data} = AccountData.for_sync(who, nil, next)
    room_ids = Enum.map(timelines, &elem(&1, 0))
    ephemeral = Ephemeral.for_sync(who, room_ids, nil, next)
    unread = Notifications.counts(who.user_id, room_ids, next)

    joined =
      Map.new(timelines, fn {room_id, {limited, timeline}} ->
        extra = {room_data[room_id] || [], ephemeral[room_id] || [], unread[room_id] || %{}}
        {room_id, joined_room(who, room_id, timeline, limited, :full, extra, opts)}
      end)

    invites = invites(memberships, nil, next)
    keys = Keys.for_sync(who, nil, next)
    body(next, joined, invited_rooms(invites), %{}, global, keys)
  end

  # Rooms the user has been in throughout come with their new events; a room
  # they joined since `since` comes with its whole state, as on a first sync.
  # When there are more events than one answer carries, `next` is the last one
  # given, and nothing past it is given of anything else either.
  defp incremental_sync(who, since, opts) do
    horizon = Repo.horizon()
    memberships = Store.memberships(who.user_id)
    joined_ids = for {room_id, "join", _} <- memberships, do: room_id
    {events, next} = batch(Store.events_after(joined_ids, since, @sync_batch + 1), horizon)

    by_room =
      for {room_id, events} <- Enum.group_by(events, & &1.room_id),
          seen = History.visible(events, room_id, who.user_id),
          seen != [],
          into: %{},
          do: {room_id, seen}

    {global, room_data} = AccountData.for_sync(who, since, next)

    # a room joined since `since` comes whole: who is typing and every receipt
    new_rooms =
      for {room_id, events} <- by_room,
          Enum.any?(events, &own_join?(&1, who.user_id)),
          do: room_id

    ephemeral =
      Map.merge(
        Ephemeral.for_sync(who, joined_ids -- new_rooms, since, next),
        Ephemeral.for_sync(who, new_rooms, nil, next)
      )

    # a room whose account data or ephemeral events changed comes too, though
    # nothing was said in it
    room_ids =
      Enum.uniq(
        Map.keys(by_room) ++
          Enum.filter(Map.keys(room_data), &(&1 in joined_ids)) ++ Map.keys(ephemeral)
      )

    unread = Notifications.counts(who.user_id, room_ids, next)

    joined =
      for room_id <- room_ids, into: %{} do
        room_events = by_room[room_id] || []
        kind = if room_id in new_rooms, do: :full, else: :none
        extra = {room_data[room_id] || [], ephemeral[room_id] || [], unread[room_id] || %{}}
        {room_id, joined_room(who, room_id, room_events, false, kind, extra, opts)}
      end

    invites = invites(memberships, since, next)
    left = leaves(memberships, since, next)
    keys = Keys.for_sync(who, since, next)

    body = body(next, joined, invited_rooms(invites), left_rooms(left, who), global, keys)
    quiet? = keys.to_device == [] and keys.changed == [] and keys.left == []

    if joined == %{} and invites == [] and left == [] and global == [] and quiet?,
      do: {:empty, body},
      else: {:news, body}
  end

  # Events past the horizon are the next sync's.
  defp batch(events, horizon) do
    case Enum.take_while(events, &(&1.id <= horizon)) do
      ready when length(ready) > @sync_batch ->
        ready = Enum.take(ready, @sync_batch)
        {ready, List.last(ready).id}

      ready ->
        {ready, horizon}
    end
  end

  defp own_join?(
         %{
           event_type: "m.room.member",
           state_key: user,
           pdu: %{"content" => %{"membership" => "join"}}
         },
         user
       ),
       do: true

  defp own_join?(_, _), do: false

  defp trim(events) when length(events) > @sync_timeline, do: {true, Enum.drop(events, 1)}
  defp trim(events), do: {false, events}

  # `:full`: the state as it stands, less what the timeline itself carries.
  defp joined_room(who, room_id, timeline, limited, kind, extra, opts) do
    {account_data, ephemeral, unread} = extra
    in_timeline = MapSet.new(timeline, & &1.event_id)

    state =
      case {kind, Room.state(room_id)} do
        {:full, {:ok, state}} ->
          for {_, pdu} <- state,
              not MapSet.member?(in_timeline, pdu["event_id"]),
              do: client_event(pdu)

        _ ->
          []
      end

    timeline_body = %{
      "events" => SukhiMatrix.Relations.render(timeline, room_id, who),
      "limited" => limited
    }

    timeline_body =
      case timeline do
        [first | _] -> Map.put(timeline_body, "prev_batch", first.id)
        [] -> timeline_body
      end

    room = %{
      "timeline" => timeline_body,
      "state" => %{"events" => state},
      "ephemeral" => %{"events" => ephemeral},
      "account_data" => %{"events" => account_data}
    }

    # by thread, if the filter asked
    Map.merge(room, Notifications.for_sync(unread, opts[:thread_counts]))
  end

  # The membership events that changed since `since` (all of them, on a
  # first sync) up to `upto`, each with its room: invites, and leaves or bans.
  defp invites(memberships, since, upto), do: changed(memberships, ["invite"], since, upto)
  defp leaves(memberships, since, upto), do: changed(memberships, ["leave", "ban"], since, upto)

  defp changed(memberships, kinds, since, upto) do
    for {room_id, m, event_id} <- memberships,
        m in kinds,
        record <- [Store.event(event_id)],
        record != nil and after?(record.id, since) and record.id <= upto,
        do: {room_id, record}
  end

  # An invite, with what the room shows of itself to someone not yet in it.
  defp invited_rooms(invites) do
    Map.new(invites, fn {room_id, record} ->
      # a room we are not in has only what the inviter sent with the invite
      sent = get_in(record.pdu, ["unsigned", "invite_room_state"]) || []

      stripped =
        case Room.state(room_id) do
          {:ok, state} ->
            kept = for {{type, ""}, pdu} <- state, type in @invite_state, do: stripped(pdu)
            if kept == [], do: sent, else: kept

          _ ->
            sent
        end

      {room_id, %{"invite_state" => %{"events" => stripped ++ [stripped(record.pdu)]}}}
    end)
  end

  defp stripped(pdu), do: Map.take(pdu, ~w(type state_key sender content))

  defp left_rooms(left, who) do
    Map.new(left, fn {room_id, record} ->
      {room_id,
       %{
         "timeline" => %{"events" => [client_event(record, who)], "limited" => false},
         "state" => %{"events" => []},
         "account_data" => %{"events" => []}
       }}
    end)
  end

  defp after?(_id, nil), do: true
  defp after?(id, since), do: id > since

  defp body(next, joined, invited, left, account_data, keys) do
    %{
      "next_batch" => next,
      "rooms" => %{"join" => joined, "invite" => invited, "leave" => left, "knock" => %{}},
      "account_data" => %{"events" => account_data},
      "presence" => %{"events" => []},
      "to_device" => %{"events" => keys.to_device},
      "device_lists" => %{"changed" => keys.changed, "left" => keys.left},
      "device_one_time_keys_count" => keys.counts,
      "device_unused_fallback_key_types" => keys.fallback
    }
  end

  # ── shapes ──────────────────────────────────────────────────────────────

  # A token the client got from us: a UUIDv7. "" (the `start` of an empty
  # page of messages) is read as none.
  defp token(nil), do: {:ok, nil}
  defp token(""), do: {:ok, nil}

  defp token(t) do
    case Ecto.UUID.cast(t) do
      {:ok, id} -> {:ok, id}
      :error -> error(400, "M_INVALID_PARAM", "Unknown token")
    end
  end

  @doc """
  An event as clients see it (Client-Server API, "ClientEvent"): no hashes,
  signatures or graph. Given the stored record and who is reading, the
  sender's own client also learns which of its sends this was
  (`unsigned.transaction_id`).
  """
  @spec client_event(map() | struct(), Auth.t() | nil) :: map()
  def client_event(pdu_or_record, who \\ nil)

  def client_event(%{pdu: pdu, txn: txn}, %Auth{device_id: device, user_id: user}) do
    event = client_event(pdu)
    prefix = device <> "/"

    if pdu["sender"] == user and is_binary(txn) and String.starts_with?(txn, prefix),
      do: put_in(event, ["unsigned", "transaction_id"], String.replace_prefix(txn, prefix, "")),
      else: event
  end

  def client_event(%{pdu: pdu}, _who), do: client_event(pdu)

  def client_event(pdu, _who) when is_map(pdu) do
    pdu
    |> Map.take(~w(event_id type sender content state_key origin_server_ts room_id redacts))
    |> Map.put("unsigned", Map.get(pdu, "unsigned", %{}))
  end

  defp room_quota(%Auth{user_id: user_id}) do
    if Store.rooms_made(user_id) < Limits.get(:rooms_per_user),
      do: :ok,
      else: error(400, "M_RESOURCE_LIMIT_EXCEEDED", "You have made too many rooms")
  end

  defp invite_count(ids) do
    if length(ids) <= Limits.get(:invites_per_room),
      do: :ok,
      else: error(400, "M_INVALID_PARAM", "Too many invites at once")
  end

  defp user_ids(ids) when is_list(ids) do
    if Enum.all?(
         ids,
         &(is_binary(&1) and String.starts_with?(&1, "@") and Self.domain(&1) != nil)
       ),
       do: {:ok, ids},
       else: error(400, "M_INVALID_PARAM", "invite must be a list of user IDs")
  end

  defp user_ids(_), do: error(400, "M_INVALID_PARAM", "invite must be a list of user IDs")

  defp string_or_nil(nil, _), do: :ok
  defp string_or_nil(s, _) when is_binary(s), do: :ok
  defp string_or_nil(_, field), do: error(400, "M_INVALID_PARAM", "#{field} must be a string")

  defp forbidden(message), do: error(403, "M_FORBIDDEN", message)

  defp error(status, errcode, message), do: {status, %{"errcode" => errcode, "error" => message}}
end
