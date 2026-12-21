# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Relations do
  @moduledoc """
  Events that relate to other events (`m.relates_to`: threads, edits,
  references), as the Client-Server API has the server show them (Relationships,
  Threading, Event replacements): what is bundled into the parent's
  `unsigned["m.relations"]`.

    * `m.thread`: `latest_event` (the newest message of the thread, itself with
      its `m.replace`), `count`, `current_user_participated`;
    * `m.replace`: the newest valid edit, as a whole event (valid: the same
      sender and type as the original, neither a state event, the original not
      itself an edit, and `m.new_content` present unless encrypted; newest by
      `origin_server_ts`, then the larger `event_id`). The original's content is
      never replaced here;
    * `m.reference`: `chunk` of `%{"event_id" => ...}`.

  `m.annotation` (reactions) is not bundled: the spec says the server does
  not. A reaction is found by `GET /relations/{eventId}/m.annotation`.

  Only what the reader may see counts (`SukhiMatrix.History`), and a relation
  whose event was redacted is gone (its content, and the relation with it, is
  taken out). An edit is not bundled with an original that was redacted.

  Events are found by the event they relate to, by an index on the stored
  event. The related events of a page of parents are read as light rows (no
  content), so a thread of thousands only costs its rows. TODO: past tens of
  thousands of events in one thread, keep the count and the newest in an index
  as `SukhiMatrix.Topics` should.
  """

  import Ecto.Query

  alias SukhiMatrix.{Client, History, Repo, Store}
  alias SukhiMatrix.Schema.Event

  @max_refs 100
  @max_rows 5_000

  @relates "(?->'content'->'m.relates_to'->>'event_id')"
  @rel_type "(?->'content'->'m.relates_to'->>'rel_type')"

  @doc "The event a pdu relates to and how: `{rel_type, event_id}` or nil."
  @spec relation(map()) :: {String.t(), String.t()} | nil
  def relation(%{"content" => %{"m.relates_to" => %{"rel_type" => t, "event_id" => id}}})
      when is_binary(t) and is_binary(id),
      do: {t, id}

  def relation(_), do: nil

  @doc """
  The events of `room_id` that relate to any of `parent_ids`, as light rows,
  oldest first: `id` (record), `event_id`, `sender`, `type`, `state_key`,
  `parent`, `rel`, `ts`, `new_content?`. `rel` is a list when given: only
  those relation types.
  """
  @spec related(String.t(), [String.t()], keyword()) :: [map()]
  def related(room_id, parent_ids, opts \\ [])
  def related(_room_id, [], _opts), do: []

  def related(room_id, parent_ids, opts) do
    q =
      from e in Event,
        where:
          e.room_id == ^room_id and e.kind == "timeline" and
            fragment(@relates, e.pdu) in ^parent_ids,
        order_by: [asc: e.id],
        select: %{
          id: e.id,
          event_id: e.event_id,
          sender: e.sender,
          type: e.event_type,
          state_key: e.state_key,
          parent: fragment(@relates, e.pdu),
          rel: fragment(@rel_type, e.pdu),
          ts: fragment("COALESCE((?->>'origin_server_ts')::bigint, 0)", e.pdu),
          new_content?: fragment("(?->'content'->'m.new_content') IS NOT NULL", e.pdu)
        }

    q = if rels = opts[:rel], do: where(q, [e], fragment(@rel_type, e.pdu) in ^rels), else: q
    q = if types = opts[:types], do: where(q, [e], e.event_type in ^types), else: q
    Repo.all(q)
  end

  @doc """
  What to bundle into the `unsigned["m.relations"]` of these records (all of
  one room) for `who`: `%{event_id => %{"m.thread" => ..., ...}}`, only the
  ones that have any. `thread: false` leaves the thread out (for the events
  inside an aggregation).
  """
  @spec bundle([%Event{}], String.t(), SukhiMatrix.Auth.t(), keyword()) :: %{String.t() => map()}
  def bundle(records, room_id, who, opts \\ [])
  def bundle([], _room_id, _who, _opts), do: %{}

  def bundle(records, room_id, who, opts) do
    parents = Map.new(records, &{&1.event_id, &1})

    rows =
      room_id
      |> related(Map.keys(parents), rel: ["m.thread", "m.replace", "m.reference"])
      |> History.visible(room_id, who.user_id)
      |> Enum.group_by(& &1.parent)

    by_parent =
      for {id, parent} <- parents,
          rows[id] != nil,
          aggregated = aggregate(parent, rows[id], room_id, who, opts),
          aggregated != %{},
          into: %{},
          do: {id, aggregated}

    by_parent
  end

  defp aggregate(parent, rows, room_id, who, opts) do
    by_rel = Enum.group_by(rows, & &1.rel)

    %{}
    |> put(
      "m.thread",
      if(opts[:thread] == false, do: nil, else: thread(parent, by_rel["m.thread"], room_id, who))
    )
    |> put("m.replace", replace(parent, by_rel["m.replace"]))
    |> put("m.reference", reference(by_rel["m.reference"]))
  end

  defp put(map, _key, nil), do: map
  defp put(map, key, value), do: Map.put(map, key, value)

  defp thread(_parent, nil, _room_id, _who), do: nil

  defp thread(parent, rows, room_id, who) do
    latest = List.last(rows)

    %{
      "latest_event" => latest_event(latest.event_id, room_id, who),
      "count" => length(rows),
      "current_user_participated" =>
        parent.sender == who.user_id or Enum.any?(rows, &(&1.sender == who.user_id))
    }
  end

  # the newest message of a thread, with its own edit
  defp latest_event(event_id, room_id, who) do
    record = Store.event(event_id)
    [event] = render([record], room_id, who, thread: false)
    event
  end

  defp replace(parent, rows) do
    original = parent.pdu

    valid =
      if is_nil(rows) or original["state_key"] != nil or redacted?(original) or
           match?({"m.replace", _}, relation(original)) do
        []
      else
        Enum.filter(rows, fn r ->
          r.sender == parent.sender and r.type == parent.event_type and r.state_key == nil and
            (r.new_content? or r.type == "m.room.encrypted")
        end)
      end

    case Enum.max_by(valid, &{&1.ts, &1.event_id}, fn -> nil end) do
      nil -> nil
      edit -> Client.client_event(Store.event(edit.event_id))
    end
  end

  defp redacted?(pdu), do: get_in(pdu, ["unsigned", "redacted_because"]) != nil

  defp reference(nil), do: nil

  defp reference(rows),
    do: %{"chunk" => rows |> Enum.take(@max_refs) |> Enum.map(&%{"event_id" => &1.event_id})}

  @doc """
  Records as clients see them (`Client.client_event/2`), each with the
  `m.relations` bundled into its `unsigned` that `bundle/4` has for it.
  """
  @spec render([%Event{}], String.t(), SukhiMatrix.Auth.t(), keyword()) :: [map()]
  def render(records, room_id, who, opts \\ []) do
    bundles = bundle(records, room_id, who, opts)

    for record <- records do
      event = Client.client_event(record, who)

      case bundles[record.event_id] do
        nil -> event
        relations -> put_in(event, ["unsigned", "m.relations"], relations)
      end
    end
  end

  @doc """
  The per-thread counts `/sync` gives when the filter has
  `unread_thread_notifications`: `%{thread_root => %{"notification_count" => n,
  "highlight_count" => 0}}` for the threads with something unread. A thread
  message counts when another user sent it, the reader may see it, and it is
  after what they have read of that thread (their `m.read` / `m.read.private`
  receipt for the thread, or an unthreaded one for the room: the later).

  Every message of another user counts as a notification: push rules do not
  decide (the rooms' own `unread_notifications` are not given at all yet), and
  there are no highlights.
  """
  @spec thread_notifications(String.t(), String.t()) :: %{String.t() => map()}
  def thread_notifications(room_id, user_id) do
    positions = SukhiMatrix.Store.Receipts.positions(room_id, user_id)
    unthreaded = positions[""]

    q =
      from e in Event,
        where:
          e.room_id == ^room_id and e.kind == "timeline" and e.sender != ^user_id and
            fragment(@rel_type, e.pdu) == "m.thread",
        order_by: [asc: e.id],
        limit: @max_rows,
        select: %{id: e.id, parent: fragment(@relates, e.pdu)}

    q = if unthreaded, do: where(q, [e], e.id > ^unthreaded), else: q

    Repo.all(q)
    |> History.visible(room_id, user_id)
    |> Enum.group_by(& &1.parent)
    |> Enum.flat_map(fn {root, rows} ->
      read = SukhiMatrix.Store.Receipts.position(positions, root)
      n = Enum.count(rows, &(read == nil or &1.id > read))
      if n > 0, do: [{root, %{"notification_count" => n, "highlight_count" => 0}}], else: []
    end)
    |> Map.new()
  end
end
