# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Federation.Membership do
  @moduledoc """
  Our users joining, leaving and inviting across servers: the calling side
  of `make_join`/`send_join`, `make_leave`/`send_leave` and `invite`.

  A join asks the servers it is given, in order, until one lets the user in.
  What comes back (the room's state and its auth chain, signed by other
  servers) is checked before anything is kept: every event's signature and
  hash (`SukhiMatrix.Federation.Check`), the room's create event, and each
  event against its own auth events and our join against the state. The
  events that make the state are kept as outliers; our join is the room's
  first event here, and its only extremity.

  Not done: send_join v1 for servers that lack v2; `omit_members`; checking
  `join_authorised_via_users_server` of restricted joins; third party invites.
  """

  alias Polyjuice.Util.RoomVersion
  alias SukhiMatrix.Federation.{Check, Client, Self}
  alias SukhiMatrix.{Pdu, Room, Rules, Store, Wake}
  alias SukhiMatrix.Room.Events

  require Logger

  @type result :: {:ok, String.t()} | {:error, term()}

  # versions we can make rooms and check events in; the others are not offered
  defp versions, do: RoomVersion.supported_versions() -- ["1", "2"]

  @doc """
  Join `room_id` as `user_id` through `servers` (tried in order). `profile`
  is what the join event carries (`displayname`, `avatar_url`).
  """
  @spec join(String.t(), String.t(), String.t(), [String.t()], map()) :: result()
  def join(me, user_id, room_id, servers, profile \\ %{}) do
    servers = servers |> Enum.reject(&(&1 == nil or Self.hosts?(&1))) |> Enum.uniq()

    Enum.reduce_while(servers, {:error, :no_servers}, fn server, _ ->
      case join_via(me, user_id, room_id, server, profile) do
        {:ok, _} = ok ->
          {:halt, ok}

        {:error, {:status, status, _}} = refused when status in [400, 403] ->
          # the room says no; another server of it may say the same, but it may not
          {:cont, refused}

        {:error, reason} ->
          Logger.info("federation: join through #{server} failed (#{inspect(reason)})")
          {:cont, {:error, reason}}
      end
    end)
  end

  defp join_via(me, user_id, room_id, server, profile) do
    path = "/_matrix/federation/v1/make_join/#{Client.seg(room_id)}/#{Client.seg(user_id)}"

    with {:ok, %{"event" => template, "room_version" => version}} <-
           Client.get(me, server, path, %{"ver" => versions()}),
         :ok <- supported(version),
         :ok <- template_ok(template, user_id, room_id, "join"),
         {:ok, join} <- seal(me, version, template, profile),
         {:ok, response} <- send_join(me, server, room_id, join),
         {:ok, state, pool} <- check_response(me, version, room_id, join, response) do
      keep(room_id, version, join, state, pool)
      Room.forget(room_id)
      Wake.ring([user_id])
      {:ok, room_id}
    end
  end

  defp supported(version),
    do: if(version in versions(), do: :ok, else: {:error, :unsupported_version})

  defp template_ok(template, user_id, room_id, membership) do
    ok? =
      template["type"] == "m.room.member" and template["state_key"] == user_id and
        template["sender"] == user_id and template["content"]["membership"] == membership and
        template["room_id"] in [room_id, nil]

    if ok?, do: :ok, else: {:error, :bad_template}
  end

  defp seal(me, version, template, profile) do
    {name, key} = Self.signer(me).()

    fields =
      template
      |> Map.take(~w(type sender state_key room_id depth prev_events auth_events))
      |> Map.put("content", Map.merge(profile, template["content"]))
      |> Map.put("origin_server_ts", System.system_time(:millisecond))

    case Pdu.seal(version, fields, name, key) do
      {:ok, pdu} -> {:ok, pdu}
      :error -> {:error, :unsealable}
    end
  end

  defp send_join(me, server, room_id, join) do
    path =
      "/_matrix/federation/v2/send_join/#{Client.seg(room_id)}/#{Client.seg(join["event_id"])}"

    Client.put(me, server, path, Pdu.wire(join))
  end

  # state and auth_chain: signed, hashed, each authorised by its own auth
  # events, the create event among them; our join allowed by the state.
  defp check_response(me, version, room_id, join, %{"state" => state, "auth_chain" => chain})
       when is_list(state) and is_list(chain) do
    check = &Check.event(me, version, Map.put_new(&1, "room_id", room_id))
    state_checked = Enum.map(state, check)
    chain_checked = Enum.map(chain, check)

    with true <-
           Enum.all?(state_checked ++ chain_checked, &match?({:ok, _}, &1)) ||
             {:error, :bad_event_in_response},
         state_events = for({:ok, e} <- state_checked, do: e),
         events = state_events ++ for({:ok, e} <- chain_checked, do: e),
         by_id = Map.new(events, &{&1["event_id"], &1}),
         state_map = Rules.state_of(Enum.filter(state_events, &is_binary(&1["state_key"]))),
         {:ok, create} <- create(state_map, version, room_id),
         :ok <- authorised(events, by_id, create),
         :allowed <- Rules.check(join, state_map) do
      {:ok, state_map, events}
    else
      :rejected -> {:error, :join_not_allowed_by_state}
      {:error, _} = error -> error
    end
  end

  defp check_response(_me, _version, _room_id, _join, _), do: {:error, :bad_response}

  defp create(state_map, version, room_id) do
    case state_map[{"m.room.create", ""}] do
      %{"content" => %{"room_version" => ^version}} = create ->
        if Pdu.room_id(version, create) == room_id,
          do: {:ok, create},
          else: {:error, :create_is_of_another_room}

      _ ->
        {:error, :no_create_event}
    end
  end

  defp authorised(events, by_id, create) do
    Enum.reduce_while(events, :ok, fn ev, :ok ->
      auth = for id <- ev["auth_events"], found = by_id[id], do: found
      state = Rules.state_of(auth) |> Map.put_new({"m.room.create", ""}, create)

      cond do
        ev["type"] == "m.room.create" -> {:cont, :ok}
        Rules.check(ev, state) == :allowed -> {:cont, :ok}
        true -> {:halt, {:error, :auth_failed}}
      end
    end)
  end

  defp keep(room_id, version, join, state_map, pool) do
    create = state_map[{"m.room.create", ""}]
    :ok = Store.ensure_room(room_id, version, create["sender"])
    Store.put_outliers(room_id, pool)

    state_after = Events.put_state(state_map, join)
    group = Store.put_group(room_id, state_after)

    :ok =
      Store.accept(room_id, join,
        group: group,
        state: state_after,
        extremities: [join["event_id"]]
      )
  end

  # ── leaving a room we are only invited to ───────────────────────────────

  @doc "Leave (turn down an invite to) `room_id` as `user_id` through `server`."
  @spec leave(String.t(), String.t(), String.t(), String.t()) :: result()
  def leave(me, user_id, room_id, server) do
    base = "/_matrix/federation/v1/make_leave/#{Client.seg(room_id)}/#{Client.seg(user_id)}"

    with {:ok, %{"event" => template, "room_version" => version}} <- Client.get(me, server, base),
         :ok <- supported(version),
         :ok <- template_ok(template, user_id, room_id, "leave"),
         {:ok, leave} <- seal(me, version, template, %{}),
         path =
           "/_matrix/federation/v2/send_leave/#{Client.seg(room_id)}/#{Client.seg(leave["event_id"])}",
         {:ok, _} <- Client.put(me, server, path, Pdu.wire(leave)) do
      state = Map.put(Store.state(room_id), {"m.room.member", user_id}, leave)
      :ok = Store.accept(room_id, leave, state: state)
      Room.forget(room_id)
      Wake.ring([user_id])
      {:ok, room_id}
    end
  end

  # ── inviting someone of another server ──────────────────────────────────

  @doc """
  Invite `target` (of another server) to `room_id`, which we are in:
  our event is made by the room, and kept only if `target`'s server accepts
  it and signs. `sender` is the inviting local user.
  """
  @spec invite(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def invite(me, sender, room_id, target) do
    with {:ok, state} <- Room.state(room_id),
         %{version: version} <- Store.room(room_id) do
      stripped = stripped(state)

      fields = %{
        "type" => "m.room.member",
        "sender" => sender,
        "state_key" => target,
        "content" => %{"membership" => "invite"}
      }

      Room.submit(room_id, fields, Self.signer(me),
        finalize: &remote_signed(me, version, room_id, target, stripped, &1)
      )
    else
      {:error, :not_found} -> {:error, :not_found}
      nil -> {:error, :not_found}
    end
  end

  @stripped ~w(m.room.create m.room.join_rules m.room.name m.room.avatar m.room.canonical_alias m.room.encryption m.room.topic)

  defp stripped(state) do
    for {{type, ""}, pdu} <- state,
        type in @stripped,
        do: Map.take(pdu, ~w(type state_key sender content))
  end

  # Inside the room's process: ask the other server; what comes back must be
  # our event, and signed by that server too.
  defp remote_signed(me, version, room_id, target, stripped, pdu) do
    server = Self.domain(target)
    path = "/_matrix/federation/v2/invite/#{Client.seg(room_id)}/#{Client.seg(pdu["event_id"])}"

    body = %{
      "room_version" => version,
      "event" => Pdu.wire(pdu),
      "invite_room_state" => stripped
    }

    with {:ok, %{"event" => signed}} when is_map(signed) <- Client.put(me, server, path, body),
         {:ok, checked} <- Check.event(me, version, Map.put_new(signed, "room_id", room_id)),
         true <- same_event?(checked, pdu) || {:error, :invite_event_changed},
         {:ok, redacted} <- RoomVersion.redact(version, Map.delete(checked, "event_id")),
         true <-
           Check.signed_by?(me, version, redacted, server, pdu["origin_server_ts"]) ||
             {:error, :not_signed_by_target} do
      {:ok,
       Map.put(pdu, "signatures", merge_signatures(pdu["signatures"], checked["signatures"]))}
    else
      {:error, {:status, status, body}} -> {:error, {:remote_refused, status, body}}
      {:error, _} = error -> error
      _ -> {:error, :bad_invite_response}
    end
  end

  defp same_event?(a, b), do: a["event_id"] == b["event_id"]

  defp merge_signatures(ours, theirs),
    do: Map.merge(theirs || %{}, ours || %{}, fn _server, a, b -> Map.merge(a, b) end)
end
