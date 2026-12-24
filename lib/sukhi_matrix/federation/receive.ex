# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Federation.Receive do
  @moduledoc """
  Taking in an event that came from another server, into a room this server
  is in. Two steps:

    * `prepare/4`, at the edge and in the caller's process: the room is one
      we are in, the event is well formed, hashed and signed
      (`SukhiMatrix.Federation.Check`);
    * `accept/4`, in the room's process (`SukhiMatrix.Room.accept/4`), one
      event at a time: the room's rules, against the state its own
      `auth_events` make, then against the state before it (the state of its
      `prev_events`, resolved when there are several: `StateRes`), then
      against the room's state now. An event that fails the last only is
      kept as `soft_failed`: not in the stream, not an extremity, but there
      for the events that name it. An event that fails an earlier one is
      refused (and, for now, not kept).

  Events it names that we do not have are asked of the server it came from:
  `auth_events` one by one (`GET /event`), `prev_events` with
  `get_missing_events`. At most `@budget` events are taken in for one.

  https://spec.matrix.org/v1.16/server-server-api/#checks-performed-on-receipt-of-a-pdu
  """

  alias SukhiMatrix.AppService
  alias SukhiMatrix.Federation.{Check, Client, Outbox, Self, StateRes}
  alias SukhiMatrix.{Room, Rules, Store, Wake}
  alias SukhiMatrix.Room.Events

  @budget 20
  @max_extremities 20

  @doc "The checks that need no room process. `{:ok, pdu}` has its `event_id`."
  @spec prepare(String.t(), String.t(), map()) :: {:ok, map(), String.t()} | {:error, term()}
  def prepare(me, room_id, pdu) do
    with %{version: version} <- Store.room(room_id) || {:error, :unknown_room},
         true <- resident?(room_id) || {:error, :not_in_room},
         true <- pdu["room_id"] == room_id || {:error, :wrong_room},
         true <- version not in ~w(1 2) || {:error, :unsupported_version},
         {:ok, pdu} <- Check.event(me, version, pdu) do
      {:ok, pdu, version}
    end
  end

  # some user of ours is in the room
  defp resident?(room_id), do: Enum.any?(Store.joined_users(room_id), &Self.local_user?/1)

  @doc "Take `pdu` (prepared) into the room whose process state is `st`."
  @spec accept(map(), map(), String.t(), String.t(), boolean()) ::
          {{:ok, atom()} | {:error, term()}, map()}
  def accept(st, pdu, origin, me, relay \\ false) do
    # only the event itself is sent on, not the ones fetched to take it in
    st = Map.put(st, :relay, if(relay, do: {pdu["event_id"], origin}))
    {result, st, _budget} = process(st, pdu, origin, me, @budget)
    {result, Map.delete(st, :relay)}
  end

  defp process(st, pdu, origin, me, budget) do
    cond do
      Store.event(pdu["event_id"]) != nil ->
        {{:ok, :duplicate}, st, budget}

      budget <= 0 ->
        {{:error, :too_many_missing_events}, st, budget}

      true ->
        with {:ok, auth} <- auth_events(st, pdu, origin, me, 8),
             :ok <- auth_shape(st, pdu, auth),
             :allowed <- rules(pdu, auth_state(st, auth)),
             {:ok, st, budget, gap} <- prev_events(st, pdu, origin, me, budget - 1),
             {:ok, before} <- state_before(st, pdu, gap),
             :allowed <- rules(pdu, before) do
          {result, st} = store(st, pdu, before)
          {result, st, budget}
        else
          {:error, _} = error -> {error, st, budget}
          :rejected -> {{:error, :rejected}, st, budget}
          {:error, _, st2, b} -> {{:error, :missing_prev_events}, st2, b}
        end
    end
  end

  defp rules(pdu, state), do: Rules.check(pdu, state)

  # ── auth events ─────────────────────────────────────────────────────────

  # The events named in `auth_events`, from the store or the origin. One
  # fetched is checked against its own auth events (to `depth`) and kept as
  # an outlier.
  defp auth_events(st, pdu, origin, me, depth) do
    ids = pdu["auth_events"]
    have = ids |> Store.events() |> Map.new(&{&1.event_id, &1.pdu})

    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, acc} ->
      case have[id] || fetch_outlier(st, id, origin, me, depth) do
        %{} = ev -> {:cont, {:ok, [ev | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp fetch_outlier(_st, _id, _origin, _me, 0), do: {:error, :auth_chain_too_deep}

  defp fetch_outlier(st, id, origin, me, depth) do
    with {:ok, %{"pdus" => [wire | _]}} <-
           Client.get(me, origin, "/_matrix/federation/v1/event/" <> Client.seg(id)),
         true <- wire["room_id"] == st.room_id or (wire["room_id"] == nil and st.version == "12"),
         {:ok, ev} <- Check.event(me, st.version, Map.put_new(wire, "room_id", st.room_id)),
         true <- ev["event_id"] == id or {:error, :wrong_event},
         {:ok, auth} <- auth_events(st, ev, origin, me, depth - 1),
         :allowed <- rules(ev, auth_state(st, auth)) do
      Store.put_outliers(st.room_id, [ev])
      ev
    else
      {:error, _} = error -> error
      _ -> {:error, {:bad_auth_event, id}}
    end
  end

  # The state an event is checked against first: just its own auth events
  # (and, from room version 12 where it is not among them, the create event).
  defp auth_state(st, auth) do
    state = Rules.state_of(auth)
    create = st.state[{"m.room.create", ""}]
    if create, do: Map.put_new(state, {"m.room.create", ""}, create), else: state
  end

  # They are of this room, each state once, and of the kinds that can authorise it.
  defp auth_shape(st, pdu, auth) do
    allowed = permitted(pdu)
    keys = Enum.map(auth, &{&1["type"], &1["state_key"]})

    ok? =
      length(keys) == length(Enum.uniq(keys)) and
        Enum.all?(auth, fn ev ->
          ev["room_id"] in [st.room_id, nil] and
            permitted?(allowed, {ev["type"], ev["state_key"]})
        end)

    if ok?, do: :ok, else: {:error, :bad_auth_events}
  end

  defp permitted(pdu) do
    base = [{"m.room.power_levels", ""}, {"m.room.create", ""}, {"m.room.member", pdu["sender"]}]

    case pdu do
      %{"type" => "m.room.member", "state_key" => target, "content" => content} ->
        via =
          case content["join_authorised_via_users_server"] do
            user when is_binary(user) -> [{"m.room.member", user}]
            _ -> []
          end

        base ++
          [
            {"m.room.member", target},
            {"m.room.join_rules", ""},
            {"m.room.third_party_invite", :any}
          ] ++ via

      _ ->
        base
    end
  end

  defp permitted?(allowed, {type, key}),
    do: {type, key} in allowed or {type, :any} in allowed

  # ── prev events and the state before ────────────────────────────────────

  defp prev_events(st, pdu, origin, me, budget) do
    prev = pdu["prev_events"]
    missing = missing(prev)

    if missing == [] do
      {:ok, st, budget, %{}}
    else
      {st, budget} = fetch_missing(st, pdu, missing, origin, me, budget)

      case missing(prev) do
        [] ->
          {:ok, st, budget, %{}}

        still ->
          # more than get_missing_events reaches: the state after each, from the origin
          case gap_states(st, still, origin, me) do
            {:ok, gap} -> {:ok, st, budget, gap}
            {:error, _} -> {:error, :missing_prev_events, st, budget}
          end
      end
    end
  end

  # `GET /state` at each prev event we cannot reach: its state and what
  # authorises it, checked as a join's state is, the events new to us kept
  # as outliers. At most `@gap_events` events in all.
  @gap_events 5_000
  @max_gaps 5

  defp gap_states(_st, missing, _origin, _me) when length(missing) > @max_gaps,
    do: {:error, :too_many_gaps}

  defp gap_states(st, missing, origin, me) do
    Enum.reduce_while(missing, {:ok, %{}}, fn id, {:ok, acc} ->
      case state_after(st, id, origin, me) do
        {:ok, state} -> {:cont, {:ok, Map.put(acc, id, state)}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp state_after(st, id, origin, me) do
    path = "/_matrix/federation/v1/state/" <> Client.seg(st.room_id)

    with {:ok, %{"pdus" => pdus, "auth_chain" => chain}} when is_list(pdus) and is_list(chain) <-
           Client.get(me, origin, path, %{"event_id" => id}),
         true <- length(pdus) + length(chain) <= @gap_events || {:error, :too_large},
         state_checked = Enum.map(pdus, &check_wire(st, me, &1)),
         chain_checked = Enum.map(chain, &check_wire(st, me, &1)),
         true <-
           Enum.all?(state_checked ++ chain_checked, &match?({:ok, _}, &1)) ||
             {:error, :bad_event_in_state},
         state_events = for({:ok, e} <- state_checked, do: e),
         events = state_events ++ for({:ok, e} <- chain_checked, do: e),
         state = Rules.state_of(Enum.filter(state_events, &is_binary(&1["state_key"]))),
         %{} = create <- state[{"m.room.create", ""}] || {:error, :no_create_event},
         :ok <- Check.authorised(events, Map.new(events, &{&1["event_id"], &1}), create) do
      Store.put_outliers(st.room_id, events)
      {:ok, state}
    else
      {:error, _} = error -> error
      _ -> {:error, :bad_state_response}
    end
  end

  defp missing(ids) do
    have = ids |> Store.events() |> MapSet.new(& &1.event_id)
    Enum.reject(ids, &MapSet.member?(have, &1))
  end

  # `get_missing_events`: what lies between our extremities and the ones wanted.
  defp fetch_missing(st, _pdu, missing, origin, me, budget) do
    body = %{
      "earliest_events" => Enum.map(st.extremities, & &1["event_id"]),
      "latest_events" => missing,
      "limit" => min(10, budget),
      "min_depth" => 0
    }

    path = "/_matrix/federation/v1/get_missing_events/" <> Client.seg(st.room_id)

    case Client.post(me, origin, path, body) do
      {:ok, %{"events" => events}} when is_list(events) ->
        events
        |> Enum.map(&check_wire(st, me, &1))
        |> Enum.flat_map(fn
          {:ok, ev} -> [ev]
          _ -> []
        end)
        |> Enum.sort_by(& &1["depth"])
        |> Enum.reduce({st, budget}, fn ev, {st, budget} ->
          {_result, st, budget} = process(st, ev, origin, me, budget)
          {st, budget}
        end)

      _ ->
        {st, budget}
    end
  end

  defp check_wire(st, me, wire) when is_map(wire),
    do: Check.event(me, st.version, Map.put_new(wire, "room_id", st.room_id))

  defp check_wire(_st, _me, _), do: :error

  # The state of the room before `pdu`: the room's state now, if `pdu` follows
  # all of the extremities; else what its `prev_events` leave, resolved.
  defp state_before(st, pdu, gap) do
    prev = pdu["prev_events"]

    if gap == %{} and Enum.sort(prev) == Enum.sort(Enum.map(st.extremities, & &1["event_id"])) do
      {:ok, st.state}
    else
      with {:ok, states} <- prev_states(st, prev, gap), do: StateRes.resolve(st.version, states)
    end
  end

  # `gap`: the states fetched for prev events we do not have
  defp prev_states(st, ids, gap) do
    records = Map.new(Store.events(ids), &{&1.event_id, &1})

    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, acc} ->
      case gap[id] || state_of_event(st, records[id]) do
        nil -> {:halt, {:error, :unknown_state_at_prev_event}}
        state -> {:cont, {:ok, [state | acc]}}
      end
    end)
  end

  defp state_of_event(_st, nil), do: nil
  defp state_of_event(_st, %{state_group: group}) when is_binary(group), do: Store.group(group)
  defp state_of_event(_st, _record), do: nil

  # ── keeping it ──────────────────────────────────────────────────────────

  defp store(st, pdu, before) do
    after_state = Events.put_state(before, pdu)

    case rules(pdu, st.state) do
      :allowed -> add(st, pdu, before, after_state)
      :rejected -> soft_fail(st, pdu, before, after_state)
    end
  end

  defp soft_fail(st, pdu, before, after_state) do
    group = group_for(st, pdu, before, after_state)
    :ok = Store.accept(st.room_id, pdu, kind: "soft_failed", group: group)
    {{:ok, :soft_failed}, st}
  end

  defp add(st, pdu, before, after_state) do
    group = group_for(st, pdu, before, after_state)
    prev = pdu["prev_events"]

    kept = Enum.reject(st.extremities, &(&1["event_id"] in prev))
    extremities = Enum.take(kept ++ [pdu], -@max_extremities)

    current =
      case extremities do
        [_only] -> {:ok, after_state}
        many -> resolve_extremities(st, many, pdu, after_state)
      end

    with {:ok, current} <- current,
         :ok <-
           Store.accept(st.room_id, pdu,
             group: group,
             state: if(changed?(st.state, current), do: current),
             extremities: Enum.map(extremities, & &1["event_id"]),
             also:
               relay(st, pdu, current) ++
                 AppService.Outbox.plan(st.room_id, pdu, current) ++
                 SukhiMatrix.Topics.plan(st.room_id, pdu) ++
                 SukhiMatrix.Notifications.plan(st.room_id, st.version, pdu, current)
           ) do
      st = Room.redact(%{st | extremities: extremities, state: current, group: nil}, pdu)
      st = if length(extremities) == 1, do: %{st | group: group}, else: st
      Wake.ring(Room.listeners(st.state, pdu))
      {{:ok, :accepted}, st}
    else
      {:error, _} = error -> {error, st}
    end
  end

  defp relay(%{relay: {id, origin}} = st, %{"event_id" => id} = pdu, state),
    do: Outbox.plan(st.room_id, pdu, state, [origin])

  defp relay(_st, _pdu, _state), do: []

  defp resolve_extremities(st, extremities, pdu, after_state) do
    ids = Enum.map(extremities, & &1["event_id"])
    records = Map.new(Store.events(ids -- [pdu["event_id"]]), &{&1.event_id, &1})

    this = pdu["event_id"]

    states =
      Enum.map(ids, fn
        ^this -> after_state
        id -> state_of_event(st, records[id])
      end)

    if Enum.any?(states, &is_nil/1),
      do: {:error, :unknown_state_at_extremity},
      else: StateRes.resolve(st.version, states)
  end

  defp changed?(old, new) do
    ids = fn state -> Map.new(state, fn {k, v} -> {k, v["event_id"]} end) end
    ids.(old) != ids.(new)
  end

  # the state group right after `pdu`
  defp group_for(st, pdu, before, after_state) do
    cond do
      is_binary(pdu["state_key"]) -> Store.put_group(st.room_id, after_state)
      single_prev_group(pdu) -> single_prev_group(pdu)
      true -> Store.put_group(st.room_id, before)
    end
  end

  defp single_prev_group(%{"prev_events" => [one]}) do
    case Store.event(one) do
      %{state_group: group} when is_binary(group) -> group
      _ -> nil
    end
  end

  defp single_prev_group(_), do: nil
end
