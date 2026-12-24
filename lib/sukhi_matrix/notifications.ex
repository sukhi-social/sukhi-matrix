# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Notifications do
  @moduledoc """
  What each local user has not read yet, of the events their push rules
  notify them of: the counts `/sync` gives for a room (`unread_notifications`)
  and its threads (`unread_thread_notifications`).

  The rules are asked once, when an event enters the room's stream (`plan/4`,
  for `Store.accept/3`), for every local user joined to the room but its
  sender. A yes is a row in `matrix_notifications`, in the same write as the
  event, so the `/sync` that has the event has the count too. The rules and
  the room are those of that moment: a rule changed later speaks for later
  events.

  A row goes when it is read: by a receipt (`read/4`), by the user's own event
  in the same thread (the spec takes sending as having read), when the event is
  redacted, and when the user is no longer in the room. So what is left is what
  is unread, and counting is counting rows. At most `notifications_per_room`
  (`SukhiMatrix.Limits`) are kept for a user in a room, the newest (`trim/0`).

  An event is in a thread if it relates to its root as `m.thread`, or relates
  to an event that is (an edit, a reaction), at most three steps away; every
  other is in the main timeline, the root itself too.

  It is an index: one that breaks never fails the write of an event
  (`SukhiMatrix.Repo.guarded/3`).
  """

  import Ecto.Query

  alias SukhiMatrix.{Limits, PushRules, Relations, Repo, Store}
  alias SukhiMatrix.PushRules.Match
  alias SukhiMatrix.Room.Events
  alias SukhiMatrix.Schema.Event

  require Logger

  @hops 3
  # a row has six values, and a statement holds at most 65535
  @chunk 5_000

  defmodule Row do
    @moduledoc false
    use Ecto.Schema
    @primary_key false
    schema "matrix_notifications" do
      field :user_id, :string, primary_key: true
      field :room_id, :string, primary_key: true
      field :event_id, :string, primary_key: true
      field :stream, Ecto.UUID
      field :thread_id, :string
      field :highlight, :boolean
    end
  end

  @typedoc """
  Unread in a room, by thread ("" the main timeline): how many, and how many
  of them are highlights.
  """
  @type counts :: %{String.t() => {non_neg_integer(), non_neg_integer()}}

  # ── an event enters ─────────────────────────────────────────────────────

  @doc """
  What to run in the write that keeps `pdu` (functions of the repo, for
  `Store.accept/3`'s `:also`). `state` is the room's state after it.
  """
  @spec plan(String.t(), String.t(), map(), Events.state()) :: [(module() -> term())]
  def plan(room_id, version, pdu, state) do
    thread = thread(room_id, pdu, @hops)
    notified = notified(version, pdu, state)

    [
      fn repo ->
        Repo.guarded(repo, "notifications of #{room_id}", fn ->
          seen_by_sender(repo, room_id, pdu, thread)
          gone(repo, room_id, pdu)
          insert(repo, room_id, pdu, thread, notified)
        end)
      end
    ]
  rescue
    e ->
      Logger.error("notifications of #{room_id} not made: #{inspect(e.__struct__)}")
      []
  end

  defp notified(version, pdu, state) do
    joined =
      for {{"m.room.member", user}, %{"content" => %{"membership" => "join"} = content}} <- state,
          do: {user, content["displayname"]}

    local =
      for {user, name} <- joined,
          user != pdu["sender"],
          SukhiMatrix.local_user?(user),
          do: {user, name}

    rules = Store.account_data_of(Enum.map(local, &elem(&1, 0)), "m.push_rules")
    may_notify? = &Events.may_notify?(version, pdu["sender"], &1, state)

    for {user, name} <- local,
        room = %{member_count: length(joined), display_name: name, may_notify?: may_notify?},
        outcome = user |> PushRules.ruleset(rules[user]) |> Match.outcome(pdu, room),
        outcome != :none,
        do: {user, outcome == :highlight}
  end

  defp insert(_repo, _room_id, _pdu, _thread, []), do: :ok

  defp insert(repo, room_id, %{"event_id" => event_id}, thread, notified) do
    stream = repo.one!(from e in Event, where: e.event_id == ^event_id, select: e.id)

    rows =
      for {user, highlight} <- notified do
        %{
          user_id: user,
          room_id: room_id,
          event_id: event_id,
          stream: stream,
          thread_id: thread,
          highlight: highlight
        }
      end

    for chunk <- Enum.chunk_every(rows, @chunk),
        do: repo.insert_all(Row, chunk, on_conflict: :nothing)

    :ok
  end

  defp seen_by_sender(repo, room_id, %{"sender" => sender}, thread) do
    if SukhiMatrix.local_user?(sender) do
      repo.delete_all(
        from n in Row,
          where: n.user_id == ^sender and n.room_id == ^room_id and n.thread_id == ^thread
      )
    end
  end

  # whoever left, or was taken out, has nothing unread in the room
  defp gone(repo, room_id, %{"type" => "m.room.member", "state_key" => user} = pdu) do
    if get_in(pdu, ["content", "membership"]) != "join" do
      repo.delete_all(from n in Row, where: n.user_id == ^user and n.room_id == ^room_id)
    end
  end

  defp gone(_repo, _room_id, _pdu), do: :ok

  defp thread(_room_id, _pdu, 0), do: ""

  defp thread(room_id, pdu, hops) do
    case Relations.relation(pdu) do
      nil ->
        ""

      {"m.thread", root} ->
        root

      {_other, parent} ->
        case Store.event(parent) do
          %{room_id: ^room_id, pdu: pdu} -> thread(room_id, pdu, hops - 1)
          _ -> ""
        end
    end
  end

  # ── it is read, or gone ─────────────────────────────────────────────────

  @doc """
  The user has read up to the record `event_at`: of the whole room
  (`thread_id` ""), of its main timeline ("main"), or of a thread.
  """
  @spec read(String.t(), String.t(), String.t(), String.t()) :: :ok
  def read(user_id, room_id, thread_id, event_at) do
    q =
      from n in Row,
        where: n.user_id == ^user_id and n.room_id == ^room_id and n.stream <= ^event_at

    q =
      case thread_id do
        "" -> q
        "main" -> where(q, [n], n.thread_id == "")
        root -> where(q, [n], n.thread_id == ^root)
      end

    Repo.delete_all(q)
    :ok
  end

  @doc "The event was redacted: it is no one's notification."
  @spec redacted(String.t()) :: :ok
  def redacted(event_id) do
    Repo.delete_all(from n in Row, where: n.event_id == ^event_id)
    :ok
  end

  @doc "The room's messages stored before the record `before` are not kept any more."
  @spec dropped(String.t(), String.t()) :: :ok
  def dropped(room_id, before) do
    Repo.delete_all(from n in Row, where: n.room_id == ^room_id and n.stream < ^before)
    :ok
  end

  @doc "Keep the newest of each user in each room, as many as `SukhiMatrix.Limits` says."
  @spec trim() :: :ok
  def trim do
    places =
      from n in Row,
        windows: [newest: [partition_by: [n.user_id, n.room_id], order_by: [desc: n.stream]]],
        select: %{
          user_id: n.user_id,
          room_id: n.room_id,
          event_id: n.event_id,
          place: over(row_number(), :newest)
        }

    Repo.delete_all(
      from n in Row,
        join: p in subquery(places),
        on: p.user_id == n.user_id and p.room_id == n.room_id and p.event_id == n.event_id,
        where: p.place > ^Limits.get(:notifications_per_room)
    )

    :ok
  end

  # ── counting ────────────────────────────────────────────────────────────

  @doc """
  What the user has not read in each of these rooms, up to the record `upto`.
  A room with nothing is left out.
  """
  @spec counts(String.t(), [String.t()], String.t()) :: %{String.t() => counts()}
  def counts(_user_id, [], _upto), do: %{}

  def counts(user_id, room_ids, upto) do
    Repo.all(
      from n in Row,
        where: n.user_id == ^user_id and n.room_id in ^room_ids and n.stream <= ^upto,
        group_by: [n.room_id, n.thread_id],
        select: {n.room_id, n.thread_id, count(), filter(count(), n.highlight)}
    )
    |> Enum.group_by(&elem(&1, 0), fn {_, thread, n, highlights} -> {thread, {n, highlights}} end)
    |> Map.new(fn {room_id, threads} -> {room_id, Map.new(threads)} end)
  end

  @doc """
  A room's part of `/sync`: `unread_notifications`, and, `by_thread?`,
  `unread_thread_notifications` for the threads that have any. Told apart, the
  room's own count is its main timeline's; otherwise it is all of them.
  """
  @spec for_sync(counts(), boolean()) :: map()
  def for_sync(counts, false) do
    all = Map.values(counts)
    n = all |> Enum.map(&elem(&1, 0)) |> Enum.sum()
    highlights = all |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    %{"unread_notifications" => shown({n, highlights})}
  end

  def for_sync(counts, true) do
    {main, threads} = Map.pop(counts, "", {0, 0})
    room = %{"unread_notifications" => shown(main)}

    if threads == %{} do
      room
    else
      threads = Map.new(threads, fn {root, count} -> {root, shown(count)} end)
      Map.put(room, "unread_thread_notifications", threads)
    end
  end

  defp shown({n, highlights}), do: %{"notification_count" => n, "highlight_count" => highlights}
end
