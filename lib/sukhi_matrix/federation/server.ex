# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Federation.Server do
  @moduledoc """
  The Server-Server API endpoints other servers call on us.
  `SukhiMatrix.Plug` routes here after `SukhiMatrix.Federation.Auth` has said
  which server is calling (`caller`: `origin` and `destination`, the name it
  called us by); each function answers `{status, body}`.

  Every endpoint about a room needs the caller to be in it (some user of its
  server has a membership there), except the ones that let it in: `make_join`,
  `send_join`, `make_leave`, `send_leave` and `invite`.

  https://spec.matrix.org/v1.16/server-server-api/
  """

  alias Polyjuice.Util.RoomVersion
  alias SukhiMatrix.Federation.{Auth, Check, Edu, Keys, Receive, Self}
  alias SukhiMatrix.{Pdu, Room, Rules, Store, Wake}
  alias SukhiMatrix.Client.Profile
  alias SukhiMatrix.Room.Events
  alias SukhiMatrix.Store.Directory, as: DirStore

  require Logger

  @type reply :: {pos_integer(), map()}
  @type caller :: Auth.caller()

  @max_pdus 50
  @max_edus 100
  @max_backfill 100

  # ── directory and profiles ──────────────────────────────────────────────

  @doc "`GET /query/directory?room_alias=`: which room an alias of ours names."
  @spec query_directory(caller(), map()) :: reply()
  def query_directory(%{destination: me}, %{"room_alias" => "#" <> _ = name}) do
    with true <- Self.domain(name) == me,
         %{room_id: room_id} <- DirStore.find_alias(name) do
      {200, %{"room_id" => room_id, "servers" => [me]}}
    else
      _ -> error(404, "M_NOT_FOUND", "Room alias #{name} not found.")
    end
  end

  def query_directory(_caller, _query),
    do: error(400, "M_INVALID_PARAM", "room_alias must be an alias")

  @doc "`GET /query/profile?user_id=&field=`: the profile of a user of ours."
  @spec query_profile(caller(), map()) :: reply()
  def query_profile(%{destination: me}, %{"user_id" => "@" <> _ = user} = query) do
    with true <- Self.domain(user) == me,
         {:ok, profile} <- Profile.profile(user) do
      case query["field"] do
        nil -> {200, profile}
        f when f in ["displayname", "avatar_url"] -> {200, Map.take(profile, [f])}
        _ -> error(400, "M_INVALID_PARAM", "No such profile field")
      end
    else
      {:error, reason} when reason != :not_found ->
        error(503, "M_UNKNOWN", "Profiles cannot be read right now")

      _ ->
        error(404, "M_NOT_FOUND", "No such user here")
    end
  end

  def query_profile(_caller, _query), do: error(400, "M_INVALID_PARAM", "user_id is required")

  # ── transactions ────────────────────────────────────────────────────────

  @doc """
  `PUT /send/{txnId}`: events and ephemeral events. Each event is taken in
  by itself; the answer says which were not, and why. A transaction is not
  remembered: an event seen again is answered as taken (`:duplicate`).
  EDUs are taken in by `SukhiMatrix.Federation.Edu`; they have no answer.
  """
  @spec send(caller(), String.t(), map()) :: reply()
  def send(%{origin: origin, destination: me}, _txn, %{"pdus" => pdus} = body)
      when is_list(pdus) do
    edus = body["edus"] || []

    cond do
      length(pdus) > @max_pdus ->
        error(400, "M_TOO_LARGE", "At most #{@max_pdus} PDUs")

      not is_list(edus) or length(edus) > @max_edus ->
        error(400, "M_TOO_LARGE", "At most #{@max_edus} EDUs")

      true ->
        results = Map.new(pdus, &take_in(me, origin, &1))
        Enum.each(edus, &Edu.take(origin, me, &1))
        {200, %{"pdus" => results}}
    end
  end

  def send(_caller, _txn, _body), do: error(400, "M_BAD_JSON", "pdus must be a list")

  @doc "`POST /user/keys/query`."
  @spec user_keys_query(caller(), map()) :: reply()
  def user_keys_query(caller, body), do: Keys.query(caller, body)

  @doc "`POST /user/keys/claim`."
  @spec user_keys_claim(caller(), map()) :: reply()
  def user_keys_claim(caller, body), do: Keys.claim(caller, body)

  defp take_in(me, origin, %{"room_id" => room_id} = wire) when is_binary(room_id) do
    case Receive.prepare(me, room_id, wire) do
      {:ok, pdu, _version} ->
        case Room.accept(room_id, pdu, origin, me) do
          {:ok, _} -> {pdu["event_id"], %{}}
          {:error, reason} -> refused(pdu["event_id"], reason)
        end

      {:error, reason} ->
        # the event's ID needs the room's version
        id =
          with %{version: v} <- Store.room(room_id), {:ok, id} <- Pdu.event_id(v, wire) do
            id
          else
            _ -> "$unknown"
          end

        refused(id, reason)
    end
  end

  defp take_in(_me, _origin, _), do: refused("$unknown", :malformed)

  # the reason, never the event
  defp refused(event_id, reason) do
    Logger.info("federation: event refused (#{inspect(reason)})")
    {event_id, %{"error" => inspect(reason)}}
  end

  # ── joining and leaving ─────────────────────────────────────────────────

  @doc "`GET /make_join/{roomId}/{userId}`: a join event for the other server to fill in and sign."
  @spec make_join(caller(), String.t(), String.t(), [String.t()]) :: reply()
  def make_join(caller, room_id, user_id, versions),
    do: make(caller, room_id, user_id, versions, "join")

  @doc "`GET /make_leave/{roomId}/{userId}`."
  @spec make_leave(caller(), String.t(), String.t()) :: reply()
  def make_leave(caller, room_id, user_id), do: make(caller, room_id, user_id, nil, "leave")

  defp make(%{origin: origin}, room_id, user_id, versions, membership) do
    with :ok <- own_user(origin, user_id),
         {:ok, snap} <- snapshot(room_id),
         :ok <- version_ok(snap.version, versions) do
      content = %{"membership" => membership}

      fields = %{
        "type" => "m.room.member",
        "sender" => user_id,
        "state_key" => user_id,
        "content" => content,
        "room_id" => room_id,
        "origin_server_ts" => System.system_time(:millisecond),
        "depth" => (snap.extremities |> Enum.map(& &1["depth"]) |> Enum.max()) + 1,
        "prev_events" => Enum.map(snap.extremities, & &1["event_id"])
      }

      fields =
        Map.put(fields, "auth_events", Events.auth_events(snap.version, fields, snap.state))

      # asked of the rules as the other server will make it: with an ID of its own making
      case Rules.check(Map.put(fields, "event_id", "$template"), snap.state) do
        :allowed ->
          {200,
           %{
             "room_version" => snap.version,
             "event" => Map.delete(fields, "room_id") |> Map.put("room_id", room_id)
           }}

        :rejected ->
          error(403, "M_FORBIDDEN", "The room does not let #{user_id} #{membership}")
      end
    end
  end

  defp version_ok(_version, nil), do: :ok

  defp version_ok(version, versions) do
    if version in ((versions == [] && ["1"]) || versions),
      do: :ok,
      else:
        {400,
         %{
           "errcode" => "M_INCOMPATIBLE_ROOM_VERSION",
           "error" => "Room version #{version} is not supported by you",
           "room_version" => version
         }}
  end

  @doc "`PUT /v2/send_join/{roomId}/{eventId}`."
  @spec send_join(caller(), String.t(), String.t(), map()) :: reply()
  def send_join(caller, room_id, event_id, body),
    do: send_membership(caller, room_id, event_id, body, "join")

  @doc "`PUT /v2/send_leave/{roomId}/{eventId}`."
  @spec send_leave(caller(), String.t(), String.t(), map()) :: reply()
  def send_leave(caller, room_id, event_id, body),
    do: send_membership(caller, room_id, event_id, body, "leave")

  defp send_membership(%{origin: origin, destination: me}, room_id, event_id, body, membership) do
    with {:ok, snap} <- snapshot(room_id),
         {:ok, pdu, _version} <- prepared(me, room_id, body),
         :ok <- sent_by(pdu, origin, event_id, membership),
         {:ok, _} <- accepted(room_id, pdu, origin, me) do
      respond(membership, snap, pdu)
    end
  end

  defp prepared(me, room_id, body) do
    case Receive.prepare(me, room_id, Map.put_new(body, "room_id", room_id)) do
      {:ok, pdu, version} -> {:ok, pdu, version}
      {:error, :bad_signature} -> error(403, "M_FORBIDDEN", "Bad signature")
      {:error, reason} -> error(400, "M_BAD_JSON", "Event refused: #{inspect(reason)}")
    end
  end

  defp sent_by(pdu, origin, event_id, membership) do
    ok? =
      pdu["type"] == "m.room.member" and pdu["state_key"] == pdu["sender"] and
        pdu["content"]["membership"] == membership and Self.domain(pdu["sender"]) == origin and
        pdu["event_id"] == event_id

    if ok?, do: :ok, else: error(400, "M_BAD_JSON", "Not a #{membership} of a user of yours")
  end

  defp accepted(room_id, pdu, origin, me) do
    # a join or leave through us is told to the room's other servers by us
    case Room.accept(room_id, pdu, origin, me, relay: true) do
      {:ok, _} = ok -> ok
      {:error, :rejected} -> error(403, "M_FORBIDDEN", "The room's rules do not allow this event")
      {:error, reason} -> error(400, "M_BAD_JSON", "Event refused: #{inspect(reason)}")
    end
  end

  # What a server that joins needs: the state before its join, and what
  # authorises it.
  defp respond("join", snap, _pdu) do
    state_pdus = Map.values(snap.state)
    state_ids = Enum.map(state_pdus, & &1["event_id"])
    chain = Enum.reject(Store.auth_chain(state_ids), &(&1["event_id"] in state_ids))

    {200,
     %{
       "state" => Enum.map(state_pdus, &wire/1),
       "auth_chain" => Enum.map(chain, &wire/1),
       "members_omitted" => false,
       "servers_in_room" => servers_in(snap.state)
     }}
  end

  defp respond("leave", _snap, _pdu), do: {200, %{}}

  # ── invites ─────────────────────────────────────────────────────────────

  @doc "`PUT /v2/invite/{roomId}/{eventId}`: someone invites a user of ours."
  @spec invite(caller(), String.t(), String.t(), map()) :: reply()
  def invite(%{origin: origin, destination: me}, room_id, event_id, body) do
    with %{"event" => wire, "room_version" => version} when is_map(wire) and is_binary(version) <-
           body || :bad,
         :ok <- invite_version(version),
         {:ok, pdu} <- invite_event(me, version, room_id, event_id, origin, wire),
         :ok <- local_account(pdu["state_key"]),
         {:ok, signed} <- countersigned(version, pdu, me),
         :ok <- keep_invite(me, room_id, version, signed, body["invite_room_state"], origin) do
      Room.forget(room_id)
      Wake.ring([signed["state_key"]])
      {200, %{"event" => wire(signed)}}
    else
      :bad -> error(400, "M_BAD_JSON", "event and room_version are required")
      {_, %{}} = reply -> reply
    end
  end

  defp invite_version(version) do
    if version in RoomVersion.supported_versions() and version not in ~w(1 2),
      do: :ok,
      else:
        {400,
         %{
           "errcode" => "M_INCOMPATIBLE_ROOM_VERSION",
           "error" => "Unsupported room version",
           "room_version" => version
         }}
  end

  defp invite_event(me, version, room_id, event_id, origin, wire) do
    wire = Map.put_new(wire, "room_id", room_id)

    with {:ok, pdu} <- Check.event(me, version, wire) |> or_forbidden() do
      ok? =
        pdu["event_id"] == event_id and pdu["room_id"] == room_id and
          pdu["type"] == "m.room.member" and pdu["content"]["membership"] == "invite" and
          Self.local_user?(pdu["state_key"]) and Self.domain(pdu["sender"]) == origin

      if ok?,
        do: {:ok, pdu},
        else: error(400, "M_BAD_JSON", "Not an invite of a user of ours from you")
    end
  end

  defp or_forbidden({:ok, _} = ok), do: ok
  defp or_forbidden({:error, :bad_signature}), do: error(403, "M_FORBIDDEN", "Bad signature")

  defp or_forbidden({:error, reason}),
    do: error(400, "M_BAD_JSON", "Event refused: #{inspect(reason)}")

  defp local_account(user_id) do
    case Profile.profile(user_id) do
      {:ok, _} -> :ok
      {:error, :not_found} -> error(404, "M_NOT_FOUND", "No such user here")
      {:error, _} -> error(503, "M_UNKNOWN", "Accounts cannot be read right now")
    end
  end

  defp countersigned(version, pdu, me) do
    {name, key} = Self.signer(me).()

    case Pdu.countersign(version, pdu, name, key) do
      {:ok, signed} -> {:ok, signed}
      :error -> error(500, "M_UNKNOWN", "Could not sign")
    end
  end

  # An invite to a room we are in goes in as an event of it; to a room we are
  # not in, it is kept alone, with what the inviter says of the room.
  defp keep_invite(me, room_id, version, signed, stripped, origin) do
    case Store.room(room_id) do
      nil ->
        store_new(room_id, version, signed, stripped)

      %{version: ^version} ->
        if Enum.any?(Store.joined_users(room_id), &Self.local_user?/1) do
          case Room.accept(room_id, signed, origin, me) do
            {:ok, _} -> :ok
            {:error, reason} -> error(403, "M_FORBIDDEN", "Invite refused: #{inspect(reason)}")
          end
        else
          store_invite(room_id, signed, stripped)
        end

      _ ->
        error(400, "M_INCOMPATIBLE_ROOM_VERSION", "Another room version")
    end
  end

  defp store_new(room_id, version, signed, stripped) do
    pdu = with_stripped(signed, stripped)

    case Store.create_room(room_id, version, signed["sender"], [pdu]) do
      :ok -> :ok
      {:error, _} -> error(500, "M_UNKNOWN", "Invite not kept")
    end
  end

  # a room row exists but we are out of it: the invite takes the place of what we had
  defp store_invite(room_id, signed, stripped) do
    pdu = with_stripped(signed, stripped)
    state = Map.put(Store.state(room_id), {"m.room.member", pdu["state_key"]}, pdu)

    case Store.accept(room_id, pdu, state: state) do
      :ok -> :ok
      {:error, _} -> error(500, "M_UNKNOWN", "Invite not kept")
    end
  end

  defp with_stripped(pdu, stripped) when is_list(stripped) do
    stripped = for e <- stripped, is_map(e), do: Map.take(e, ~w(type state_key sender content))
    Map.put(pdu, "unsigned", %{"invite_room_state" => stripped})
  end

  defp with_stripped(pdu, _), do: pdu

  # ── reading a room ──────────────────────────────────────────────────────

  @doc "`GET /state/{roomId}?event_id=`: the state at an event, and what authorises it."
  @spec state(caller(), String.t(), map()) :: reply()
  def state(caller, room_id, query) do
    with {:ok, state} <- state_at(caller, room_id, query["event_id"]) do
      ids = for {_, pdu} <- state, do: pdu["event_id"]
      chain = Enum.reject(Store.auth_chain(ids), &(&1["event_id"] in ids))

      {200,
       %{"pdus" => Enum.map(Map.values(state), &wire/1), "auth_chain" => Enum.map(chain, &wire/1)}}
    end
  end

  @doc "`GET /state_ids/{roomId}?event_id=`."
  @spec state_ids(caller(), String.t(), map()) :: reply()
  def state_ids(caller, room_id, query) do
    with {:ok, state} <- state_at(caller, room_id, query["event_id"]) do
      ids = for {_, pdu} <- state, do: pdu["event_id"]
      chain = for pdu <- Store.auth_chain(ids), pdu["event_id"] not in ids, do: pdu["event_id"]
      {200, %{"pdu_ids" => ids, "auth_chain_ids" => chain}}
    end
  end

  defp state_at(caller, room_id, event_id) when is_binary(event_id) do
    with :ok <- in_room(caller, room_id) do
      case Store.event(event_id) do
        %{room_id: ^room_id, state_group: group} when is_binary(group) ->
          case Store.group(group) do
            nil -> error(404, "M_NOT_FOUND", "State at that event is not known")
            state -> {:ok, state}
          end

        _ ->
          error(404, "M_NOT_FOUND", "State at that event is not known")
      end
    end
  end

  defp state_at(_caller, _room_id, _), do: error(400, "M_MISSING_PARAM", "event_id is required")

  @doc "`GET /event/{eventId}`."
  @spec event(caller(), String.t()) :: reply()
  def event(%{destination: me} = caller, event_id) do
    case Store.event(event_id) do
      %{room_id: room_id, pdu: pdu} ->
        with :ok <- in_room(caller, room_id), do: {200, transaction(me, [pdu])}

      nil ->
        error(404, "M_NOT_FOUND", "Event not found.")
    end
  end

  @doc "`GET /backfill/{roomId}?v=&limit=`: events before the given ones, newest first."
  @spec backfill(caller(), String.t(), map(), [String.t()]) :: reply()
  def backfill(%{destination: me} = caller, room_id, query, from) do
    with :ok <- in_room(caller, room_id),
         {:ok, limit} <- limit(query["limit"]) do
      {200, transaction(me, walk(from, [], limit, room_id, MapSet.new()))}
    end
  end

  @doc "`POST /get_missing_events/{roomId}`: what lies between `earliest_events` and `latest_events`."
  @spec get_missing_events(caller(), String.t(), map()) :: reply()
  def get_missing_events(caller, room_id, body) do
    with :ok <- in_room(caller, room_id),
         {:ok, latest} <- id_list(body["latest_events"]),
         {:ok, earliest} <- id_list(body["earliest_events"]),
         {:ok, limit} <- limit(body["limit"] || 10) do
      min_depth = if is_integer(body["min_depth"]), do: body["min_depth"], else: 0
      stop = MapSet.new(earliest)
      found = walk(latest, [], limit, room_id, stop)

      {200,
       %{
         "events" =>
           found
           |> Enum.filter(&(&1["depth"] >= min_depth))
           |> Enum.reverse()
           |> Enum.map(&wire/1)
       }}
    end
  end

  # Breadth first back along prev_events, newest first, `limit` events, not
  # past `stop`, not outliers (they are not in the room's history).
  defp walk(ids, acc, limit, room_id, stop) do
    ids = Enum.reject(ids, &MapSet.member?(stop, &1))

    records =
      ids
      |> Store.events()
      |> Enum.filter(
        &(&1.room_id == room_id and &1.kind in ["timeline", "soft_failed", "history"])
      )

    {take, _} = Enum.split(Enum.sort_by(records, & &1.depth, :desc), max(limit - length(acc), 0))

    acc = acc ++ Enum.map(take, & &1.pdu)
    next = Enum.flat_map(take, &(&1.pdu["prev_events"] || []))
    stop = Enum.reduce(take, stop, &MapSet.put(&2, &1.event_id))

    if take == [] or length(acc) >= limit,
      do: acc,
      else: walk(next, acc, limit, room_id, stop)
  end

  defp transaction(me, pdus),
    do: %{
      "origin" => me,
      "origin_server_ts" => System.system_time(:millisecond),
      "pdus" => Enum.map(pdus, &wire/1)
    }

  defp limit(n) when is_integer(n) and n > 0, do: {:ok, min(n, @max_backfill)}

  defp limit(n) when is_binary(n) do
    case Integer.parse(n) do
      {n, ""} when n > 0 -> {:ok, min(n, @max_backfill)}
      _ -> error(400, "M_INVALID_PARAM", "limit must be a positive number")
    end
  end

  defp limit(_), do: error(400, "M_INVALID_PARAM", "limit must be a positive number")

  defp id_list(ids) when is_list(ids) do
    if Enum.all?(ids, &is_binary/1),
      do: {:ok, ids},
      else: error(400, "M_BAD_JSON", "Event IDs are strings")
  end

  defp id_list(_), do: error(400, "M_BAD_JSON", "Event IDs are a list")

  # ── who may ask ─────────────────────────────────────────────────────────

  defp own_user(origin, user_id) do
    if is_binary(user_id) and Self.domain(user_id) == origin and String.starts_with?(user_id, "@"),
      do: :ok,
      else: error(403, "M_FORBIDDEN", "Not a user of your server")
  end

  # The room, as its process holds it, when some user of ours is in it.
  defp snapshot(room_id) do
    with %{} <- Store.room(room_id),
         true <- Enum.any?(Store.joined_users(room_id), &Self.local_user?/1),
         {:ok, snap} <- Room.snapshot(room_id) do
      {:ok, snap}
    else
      _ -> error(404, "M_NOT_FOUND", "Unknown room")
    end
  end

  # The server has, or had, a member in the room.
  defp in_room(%{origin: origin}, room_id) do
    case Store.room(room_id) do
      nil ->
        error(404, "M_NOT_FOUND", "Unknown room")

      _ ->
        if Store.server_in_room?(room_id, origin, &Self.domain/1),
          do: :ok,
          else: error(403, "M_FORBIDDEN", "You are not in the room")
    end
  end

  defp servers_in(state) do
    for(
      {{"m.room.member", user}, %{"content" => %{"membership" => "join"}}} <- state,
      do: Self.domain(user)
    )
    |> Enum.uniq()
  end

  @doc "An event as it goes to another server: no ID of ours, nothing unsigned."
  @spec wire(map()) :: map()
  def wire(pdu), do: Map.drop(pdu, ["event_id", "unsigned"])

  @doc false
  def error(status, errcode, message),
    do: {status, %{"errcode" => errcode, "error" => message}}
end
