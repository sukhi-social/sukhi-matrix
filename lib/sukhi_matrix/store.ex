# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Store do
  @moduledoc """
  The one door to the Matrix rooms in the store (`SukhiMatrix.Repo`): the rooms,
  their events and their current state (`SukhiMatrix.Schema.Room`,
  `Event`, `State`), and what local users keep for themselves
  (`AccountData`).

  It writes only what it is given: whether an event may enter is decided
  before, by `SukhiMatrix.Rules`, and the events of one room are written
  by one process at a time (`SukhiMatrix.Room`), so a room's current
  state is read and then written without anyone in between. A batch of events
  and the state it changes is one atomic write.
  """

  import Ecto.Query

  alias SukhiMatrix.Repo
  alias SukhiMatrix.Schema.{AccountData, Event, Extremity, Room, State, StateGroup}

  @typedoc "An event as a map of its JSON, with its `event_id`."
  @type pdu :: map()

  @doc """
  Record a new room and its first events (the create event first), in one
  write. `{:error, :exists}` if a room with that ID is already here.
  """
  @spec create_room(String.t(), String.t(), String.t(), [pdu()]) :: :ok | {:error, term()}
  def create_room(room_id, version, creator, [_ | _] = pdus) do
    room = Room.changeset(%Room{}, %{room_id: room_id, version: version, creator: creator})

    case write([{:insert, {:room, room}} | steps(room_id, pdus, %{}, %{})]) do
      {:error, {:room, _}} -> {:error, :exists}
      other -> other
    end
  end

  @doc """
  Record events the room has accepted, in order, and the state they change.
  `txns` gives the client transaction ID of an event a local client sent
  (`event_id => "device/txnId"`).
  """
  @spec append(String.t(), [pdu()], %{optional(String.t()) => String.t()}) ::
          :ok | {:error, term()}
  def append(room_id, pdus, txns \\ %{}) when is_list(pdus) do
    write(steps(room_id, pdus, state_rows(room_id, pdus), txns))
  end

  defp write(steps) do
    case Repo.write_batch(steps) do
      {:ok, _} -> :ok
      {:error, step, what} -> {:error, {step, what}}
    end
  end

  # One insert per event; per `{type, state_key}`, the state record moved to
  # the last event that holds it (or made, if the room has none yet).
  defp steps(room_id, pdus, rows, txns) do
    events =
      pdus
      |> Enum.with_index()
      |> Enum.map(fn {pdu, i} ->
        {:insert, {{:event, i}, event_changeset(room_id, pdu, txns[pdu["event_id"]])}}
      end)

    state =
      pdus
      |> Enum.filter(&is_binary(&1["state_key"]))
      |> Map.new(&{{&1["type"], &1["state_key"]}, &1})
      |> Enum.map(fn {{type, key} = at, pdu} ->
        membership = membership(pdu)

        case Map.fetch(rows, at) do
          {:ok, row} ->
            {:update, {{:state, at}, State.move_changeset(row, pdu["event_id"], membership)}}

          :error ->
            attrs = %{
              room_id: room_id,
              event_type: type,
              state_key: key,
              event_id: pdu["event_id"],
              membership: membership
            }

            {:insert, {{:state, at}, State.changeset(%State{}, attrs)}}
        end
      end)

    events ++ state
  end

  defp event_changeset(room_id, pdu, txn) do
    Event.changeset(%Event{}, %{
      txn: txn,
      event_id: pdu["event_id"],
      room_id: room_id,
      event_type: pdu["type"],
      state_key: pdu["state_key"],
      sender: pdu["sender"],
      depth: pdu["depth"],
      pdu: pdu
    })
  end

  defp membership(%{"type" => "m.room.member", "content" => %{"membership" => m}})
       when is_binary(m),
       do: m

  defp membership(_pdu), do: nil

  # The state records the given events would move.
  defp state_rows(room_id, pdus) do
    case pdus
         |> Enum.filter(&is_binary(&1["state_key"]))
         |> Enum.map(& &1["type"])
         |> Enum.uniq() do
      [] ->
        %{}

      types ->
        from(s in State, where: s.room_id == ^room_id and s.event_type in ^types)
        |> Repo.all()
        |> Map.new(&{{&1.event_type, &1.state_key}, &1})
    end
  end

  @doc "The room, or nil."
  @spec room(String.t()) :: %Room{} | nil
  def room(room_id), do: Repo.one(from r in Room, where: r.room_id == ^room_id)

  @doc "The room's current state: `{type, state_key}` to its event."
  @spec state(String.t()) :: %{optional({String.t(), String.t()}) => pdu()}
  def state(room_id) do
    ids = Repo.all(from s in State, where: s.room_id == ^room_id, select: s.event_id)

    from(e in Event, where: e.event_id in ^ids)
    |> Repo.all()
    |> Map.new(&{{&1.event_type, &1.state_key}, &1.pdu})
  end

  @doc "The room's newest event, or nil: what the next event follows."
  @spec latest(String.t()) :: pdu() | nil
  def latest(room_id) do
    from(e in Event,
      where: e.room_id == ^room_id and e.kind == "timeline",
      order_by: [desc: e.id],
      limit: 1
    )
    |> Repo.one()
    |> case do
      nil -> nil
      event -> event.pdu
    end
  end

  @doc "The event, or nil."
  @spec event(String.t()) :: %Event{} | nil
  def event(event_id), do: Repo.one(from e in Event, where: e.event_id == ^event_id)

  @doc """
  The event `sender` already sent to `room_id` under this transaction ID, or
  nil.
  """
  @spec event_by_txn(String.t(), String.t(), String.t()) :: %Event{} | nil
  def event_by_txn(room_id, sender, txn) do
    Repo.one(
      from e in Event,
        where: e.room_id == ^room_id and e.sender == ^sender and e.txn == ^txn,
        limit: 1
    )
  end

  @doc """
  What decides who reads what in the room: its history visibility and
  `user_id`'s membership, every change of either, oldest first.
  """
  @spec history_changes(String.t(), String.t()) :: [%Event{}]
  def history_changes(room_id, user_id) do
    Repo.all(
      from e in Event,
        where:
          e.room_id == ^room_id and e.kind == "timeline" and
            ((e.event_type == "m.room.history_visibility" and e.state_key == "") or
               (e.event_type == "m.room.member" and e.state_key == ^user_id)),
        order_by: [asc: e.id]
    )
  end

  @doc "How many rooms `user_id` has made."
  @spec rooms_made(String.t()) :: non_neg_integer()
  def rooms_made(user_id),
    do: Repo.aggregate(from(r in Room, where: r.creator == ^user_id), :count)

  @doc "How many kinds of account data `user_id` keeps, all rooms together."
  @spec account_data_count(String.t()) :: non_neg_integer()
  def account_data_count(user_id),
    do: Repo.aggregate(from(a in AccountData, where: a.user_id == ^user_id), :count)

  @doc """
  Every room `user_id` has a membership in now, with it (`"join"`,
  `"invite"`, `"leave"`, `"ban"`, `"knock"`) and the event that set it.
  """
  @spec memberships(String.t()) :: [{String.t(), String.t(), String.t()}]
  def memberships(user_id) do
    Repo.all(
      from s in State,
        where: s.event_type == "m.room.member" and s.state_key == ^user_id,
        select: {s.room_id, s.membership, s.event_id}
    )
  end

  @doc "The events, by ID, in no order."
  @spec events([String.t()]) :: [%Event{}]
  def events([]), do: []
  def events(event_ids), do: Repo.all(from e in Event, where: e.event_id in ^event_ids)

  @doc "The rooms `user_id` is joined to now."
  @spec joined_rooms(String.t()) :: [String.t()]
  def joined_rooms(user_id) do
    Repo.all(
      from s in State,
        where:
          s.event_type == "m.room.member" and s.state_key == ^user_id and s.membership == "join",
        select: s.room_id
    )
  end

  @doc """
  The events of `room_ids` stored after the record `after` (nil: from the
  start), oldest first, at most `limit`. The stream `/sync` reads.
  """
  @spec events_after([String.t()], Ecto.UUID.t() | nil, pos_integer()) :: [%Event{}]
  def events_after([], _after, _limit), do: []

  def events_after(room_ids, after_id, limit) do
    from(e in Event,
      where: e.room_id in ^room_ids and e.kind == "timeline",
      order_by: [asc: e.id],
      limit: ^limit
    )
    |> since(after_id)
    |> Repo.all()
  end

  @doc """
  The events of `room_id` stored before the record `before` (nil: from the
  newest), newest first, at most `limit`. What `/messages` reads backwards.
  """
  @spec events_before(String.t(), Ecto.UUID.t() | nil, pos_integer()) :: [%Event{}]
  def events_before(room_id, before_id, limit) do
    q =
      from(e in Event,
        where: e.room_id == ^room_id and e.kind == "timeline",
        order_by: [desc: e.id],
        limit: ^limit
      )

    if before_id, do: Repo.all(where(q, [e], e.id < ^before_id)), else: Repo.all(q)
  end

  defp since(q, nil), do: q
  defp since(q, after_id), do: where(q, [e], e.id > ^after_id)

  @doc "Keep `event_id` only as its redaction leaves it."
  @spec redact(String.t(), pdu()) :: :ok | {:error, :not_found}
  def redact(event_id, redacted_pdu) do
    case event(event_id) do
      nil ->
        {:error, :not_found}

      event ->
        # the topic index and the unread counts follow in the same write
        Repo.locked(fn ->
          touched = SukhiMatrix.Topics.redacted(Repo, event)
          {:ok, _} = Repo.update(Event.redact_changeset(event, redacted_pdu))
          SukhiMatrix.Topics.refresh(Repo, touched)
          SukhiMatrix.Notifications.redacted(event_id)
        end)

        :ok
    end
  end

  # ── the event graph (federation) ────────────────────────────────────────

  @doc """
  Record one event of a room that other servers write in, with the state it
  leaves behind, in one write.

    * `:kind`: `"timeline"` (default), `"outlier"`, `"soft_failed"`, `"history"`
    * `:group`: the id of the state group right after it (`put_group/2`)
    * `:txn`: a local client's transaction ID
    * `:state`: the room's current state after it, `{type, key} => pdu`; when
      given, `matrix_state` is made to match it
    * `:extremities`: the event IDs that are the room's forward extremities
      after it; when given, they replace the old ones
    * `:also`: functions of the repo run in the same write (the outbox
      rows and jobs for the event: `SukhiMatrix.Federation.Outbox.plan/4`)
  """
  @spec accept(String.t(), pdu(), keyword()) :: :ok | {:error, term()}
  def accept(room_id, pdu, opts \\ []) do
    kind = Keyword.get(opts, :kind, "timeline")

    event =
      Event.changeset(%Event{}, %{
        txn: opts[:txn],
        event_id: pdu["event_id"],
        room_id: room_id,
        event_type: pdu["type"],
        state_key: pdu["state_key"],
        sender: pdu["sender"],
        depth: pdu["depth"],
        pdu: pdu,
        state_group: opts[:group],
        kind: kind
      })

    steps =
      [{:insert, {:event, event}}] ++
        state_steps(room_id, opts[:state]) ++
        extremity_steps(room_id, opts[:extremities]) ++
        for({fun, i} <- Enum.with_index(opts[:also] || []), do: {:run, {{:also, i}, fun}})

    write(steps)
  end

  defp state_steps(_room_id, nil), do: []

  defp state_steps(room_id, new) do
    rows =
      from(s in State, where: s.room_id == ^room_id)
      |> Repo.all()
      |> Map.new(&{{&1.event_type, &1.state_key}, &1})

    changes =
      for {{type, key} = at, pdu} <- new,
          rows[at] == nil or rows[at].event_id != pdu["event_id"] do
        case rows[at] do
          nil ->
            attrs = %{
              room_id: room_id,
              event_type: type,
              state_key: key,
              event_id: pdu["event_id"],
              membership: membership(pdu)
            }

            {:insert, {{:state, at}, State.changeset(%State{}, attrs)}}

          row ->
            {:update, {{:state, at}, State.move_changeset(row, pdu["event_id"], membership(pdu))}}
        end
      end

    gone = for {at, row} <- rows, not Map.has_key?(new, at), do: row.id

    drop =
      if gone == [],
        do: [],
        else: [
          {:run,
           {:state_gone, fn repo -> repo.delete_all(from s in State, where: s.id in ^gone) end}}
        ]

    changes ++ drop
  end

  defp extremity_steps(_room_id, nil), do: []

  defp extremity_steps(room_id, ids) do
    [
      {:run,
       {:extremities,
        fn repo ->
          repo.delete_all(from x in Extremity, where: x.room_id == ^room_id)

          for id <- Enum.uniq(ids) do
            repo.insert!(%Extremity{room_id: room_id, event_id: id})
          end
        end}}
    ]
  end

  @doc """
  Keep events as outliers (they authorise others and belong to no stream),
  skipping any already here. Returns the IDs actually new.
  """
  @spec put_outliers(String.t(), [pdu()]) :: [String.t()]
  def put_outliers(room_id, pdus) do
    for pdu <- pdus, event(pdu["event_id"]) == nil do
      {:ok, _} =
        Repo.write_batch([
          {:insert,
           {:event,
            event_changeset(room_id, pdu, nil) |> Ecto.Changeset.put_change(:kind, "outlier")}}
        ])

      pdu["event_id"]
    end
  end

  @doc "Keep the state `{type, key} => pdu` as a group of the room; its id."
  @spec put_group(String.t(), %{optional({String.t(), String.t()}) => pdu()}) :: String.t()
  def put_group(room_id, state) do
    triples = for {{type, key}, pdu} <- state, do: [type, key, pdu["event_id"]]
    group = Repo.insert!(%StateGroup{room_id: room_id, state: %{"s" => triples}})
    group.id
  end

  @doc "The state of a group as `{type, key} => pdu`, or nil if there is no such group."
  @spec group(String.t() | nil) :: %{optional({String.t(), String.t()}) => pdu()} | nil
  def group(nil), do: nil

  def group(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %StateGroup{state: %{"s" => triples}} <- Repo.get(StateGroup, uuid) do
      by_id = triples |> Enum.map(&Enum.at(&1, 2)) |> events() |> Map.new(&{&1.event_id, &1.pdu})
      Map.new(triples, fn [type, key, event_id] -> {{type, key}, by_id[event_id]} end)
    else
      _ -> nil
    end
  end

  @doc "Say which state group follows the event."
  @spec set_group(String.t(), String.t()) :: :ok
  def set_group(event_id, group_id) do
    Repo.update_all(from(e in Event, where: e.event_id == ^event_id),
      set: [state_group: group_id]
    )

    :ok
  end

  @doc """
  The room's forward extremities, as events. A room from before this table
  has none recorded: its newest event is the one.
  """
  @spec extremities(String.t()) :: [%Event{}]
  def extremities(room_id) do
    ids = Repo.all(from x in Extremity, where: x.room_id == ^room_id, select: x.event_id)

    case ids do
      [] ->
        case latest_record(room_id),
          do: (
            nil -> []
            record -> [record]
          )

      ids ->
        events(ids)
    end
  end

  defp latest_record(room_id) do
    Repo.one(
      from e in Event,
        where: e.room_id == ^room_id and e.kind == "timeline",
        order_by: [desc: e.id],
        limit: 1
    )
  end

  @doc "The oldest event of the room's stream (by depth), or nil."
  @spec oldest(String.t()) :: pdu() | nil
  def oldest(room_id) do
    Repo.one(
      from e in Event,
        where: e.room_id == ^room_id and e.kind in ["timeline", "history"],
        order_by: [asc: e.depth, asc: e.id],
        limit: 1,
        select: e.pdu
    )
  end

  @doc "Keep events fetched from another server as history (not in the stream); the IDs new here."
  @spec put_history(String.t(), [pdu()]) :: [String.t()]
  def put_history(room_id, pdus) do
    for pdu <- pdus, event(pdu["event_id"]) == nil do
      changeset =
        event_changeset(room_id, pdu, nil) |> Ecto.Changeset.put_change(:kind, "history")

      {:ok, _} = Repo.write_batch([{:insert, {:event, changeset}}])
      pdu["event_id"]
    end
  end

  @doc """
  Forget the room's history that was fetched from other servers: it can be
  fetched again. With `before_ms` only what was fetched before that time
  (the record ID is a UUIDv7: it holds the time). How many went.
  """
  @spec drop_history(String.t(), integer() | nil) :: non_neg_integer()
  def drop_history(room_id, before_ms \\ nil) do
    q = from(e in Event, where: e.room_id == ^room_id and e.kind == "history")
    q = if before_ms, do: where(q, [e], e.id < ^uuid_at(before_ms)), else: q
    {n, _} = Repo.delete_all(q)
    n
  end

  # the smallest UUIDv7 of a millisecond
  defp uuid_at(ms) do
    {:ok, uuid} = Ecto.UUID.load(<<ms::48, 7::4, 0::12, 2::2, 0::62>>)
    uuid
  end

  @doc """
  Forget the room's messages (not state) older than `before_ms`, from the
  stream (never an extremity): they can be asked of the room's other servers
  again. How many went.
  """
  @spec drop_old_messages(String.t(), integer()) :: non_neg_integer()
  def drop_old_messages(room_id, before_ms) do
    {n, _} =
      Repo.delete_all(
        from e in Event,
          where:
            e.room_id == ^room_id and e.kind == "timeline" and is_nil(e.state_key) and
              e.id < ^uuid_at(before_ms) and
              e.event_id not in subquery(
                from x in Extremity, where: x.room_id == ^room_id, select: x.event_id
              )
      )

    :ok = SukhiMatrix.Notifications.dropped(room_id, uuid_at(before_ms))
    n
  end

  @doc "Every room's ID."
  @spec room_ids() :: [String.t()]
  def room_ids, do: Repo.all(from r in Room, select: r.room_id)

  @doc "Rooms that have events fetched from other servers."
  @spec rooms_with_history() :: [String.t()]
  def rooms_with_history,
    do: Repo.all(from e in Event, where: e.kind == "history", distinct: true, select: e.room_id)

  @doc """
  History events (fetched from other servers, outside the stream) of the room
  before `depth`, deepest first.
  """
  @spec history_before(String.t(), integer(), pos_integer()) :: [%Event{}]
  def history_before(room_id, depth, limit) do
    Repo.all(
      from e in Event,
        where: e.room_id == ^room_id and e.kind == "history" and e.depth < ^depth,
        order_by: [desc: e.depth, desc: e.id],
        limit: ^limit
    )
  end

  @doc "The depth of the oldest event in the room's stream, or nil."
  @spec timeline_min_depth(String.t()) :: integer() | nil
  def timeline_min_depth(room_id) do
    Repo.one(
      from e in Event, where: e.room_id == ^room_id and e.kind == "timeline", select: min(e.depth)
    )
  end

  @doc "Make the room's row if it has none (a room another server made, that we join)."
  @spec ensure_room(String.t(), String.t(), String.t()) :: :ok
  def ensure_room(room_id, version, creator) do
    Repo.insert!(%Room{room_id: room_id, version: version, creator: creator},
      on_conflict: :nothing,
      conflict_target: :room_id
    )

    :ok
  end

  @doc "The users joined to the room now."
  @spec joined_users(String.t()) :: [String.t()]
  def joined_users(room_id) do
    Repo.all(
      from s in State,
        where:
          s.room_id == ^room_id and s.event_type == "m.room.member" and s.membership == "join",
        select: s.state_key
    )
  end

  @doc "Has `server` a user joined or invited in the room? `domain` reads a user ID's server."
  @spec server_in_room?(String.t(), String.t(), (String.t() -> String.t() | nil)) :: boolean()
  def server_in_room?(room_id, server, domain) do
    Repo.all(
      from s in State,
        where:
          s.room_id == ^room_id and s.event_type == "m.room.member" and
            s.membership in ["join", "invite"],
        select: s.state_key
    )
    |> Enum.any?(&(domain.(&1) == server))
  end

  @doc """
  `event_ids` and every event their `auth_events` lead to, that we have,
  as pdus (what a join response's `auth_chain` is made of).
  """
  @spec auth_chain([String.t()]) :: [pdu()]
  def auth_chain(event_ids), do: closure(event_ids, %{})

  defp closure([], seen), do: Map.values(seen)

  defp closure(ids, seen) do
    fresh = ids |> Enum.uniq() |> Enum.reject(&Map.has_key?(seen, &1))
    found = events(fresh)
    seen = Enum.reduce(found, seen, &Map.put(&2, &1.event_id, &1.pdu))
    next = Enum.flat_map(found, &(&1.pdu["auth_events"] || []))
    closure(next, seen)
  end

  # ── account data ────────────────────────────────────────────────────────

  @doc """
  A user's account data of this type, for the account (`room_id` "") or for
  one room, or nil.
  """
  @spec account_data(String.t(), String.t(), String.t()) :: %AccountData{} | nil
  def account_data(user_id, room_id, type) do
    Repo.one(
      from a in AccountData,
        where: a.user_id == ^user_id and a.room_id == ^room_id and a.data_type == ^type
    )
  end

  @doc """
  All of a user's account data, the account's and the rooms'. A user keeps
  a few dozen kinds at most, so `/sync` reads them all and keeps what is
  past its token.
  """
  @spec account_data(String.t()) :: [%AccountData{}]
  def account_data(user_id), do: Repo.all(from a in AccountData, where: a.user_id == ^user_id)

  @doc """
  The account data of this type (the account's, not a room's) each of these
  users keeps: `%{user_id => content}`.
  """
  @spec account_data_of([String.t()], String.t()) :: %{String.t() => map()}
  def account_data_of([], _type), do: %{}

  def account_data_of(user_ids, type) do
    Repo.all(
      from a in AccountData,
        where: a.user_id in ^user_ids and a.room_id == "" and a.data_type == ^type,
        select: {a.user_id, a.content}
    )
    |> Map.new()
  end

  @doc """
  Keep `content` as the user's account data of this type, in place of what
  was there, at a new place in the stream. Two writes at once: the later
  one stands.
  """
  @spec put_account_data(String.t(), String.t(), String.t(), map()) :: :ok
  def put_account_data(user_id, room_id, type, content) when is_map(content) do
    Repo.locked(fn ->
      stream = Ecto.UUID.generate(version: 7, precision: :monotonic)

      changeset =
        case account_data(user_id, room_id, type) do
          nil ->
            attrs = %{
              user_id: user_id,
              room_id: room_id,
              data_type: type,
              content: content,
              stream: stream
            }

            AccountData.changeset(%AccountData{}, attrs)

          row ->
            AccountData.content_changeset(row, content, stream)
        end

      {:ok, _} = Repo.insert_or_update(changeset)
      :ok
    end)
  end
end
