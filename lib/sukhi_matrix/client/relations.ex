# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Client.Relations do
  @moduledoc """
  The relationship endpoints (Client-Server API, "Relationships" and
  "Threading"):

    * `GET /rooms/{roomId}/relations/{eventId}[/{relType}[/{eventType}]]`
      (`dir` default `b`, `from`, `to`, `limit`, `recurse`): the events that
      relate to an event, newest first for `b`;
    * `GET /rooms/{roomId}/threads` (`include=all|participated`, `from`,
      `limit`): the thread roots of a room, the most recently written in first.

  Only what the reader may see (`SukhiMatrix.History`), in a room they are
  joined to (403); an event they may not see is 404. Every event given has its
  `m.relations` bundled (`SukhiMatrix.Relations`). Tokens are places in the
  room's stream (as `/messages` and `/sync` have): the ones this server
  gives, not the `d<depth>` of older history.

  `recurse` goes down three levels of relations (`recursion_depth` says so).
  """

  import Ecto.Query

  alias SukhiMatrix.{Auth, History, Relations, Repo, Room, Store}
  alias SukhiMatrix.Schema.Event

  @type reply :: {pos_integer(), map()}

  @default_limit 50
  @max_limit 100
  @depth 3
  @max_rows 5_000

  @doc "`GET /rooms/{roomId}/relations/{eventId}...`."
  @spec relations(Auth.t(), String.t(), String.t(), String.t() | nil, String.t() | nil, map()) ::
          reply()
  def relations(%Auth{} = who, room_id, event_id, rel_type, event_type, query) do
    with :ok <- joined(who, room_id),
         {:ok, dir} <- dir(query["dir"]),
         {:ok, limit} <- limit(query["limit"]),
         {:ok, from} <- token(query["from"]),
         {:ok, to} <- token(query["to"]),
         {:ok, recurse} <- bool(query["recurse"]),
         :ok <- parent_visible(who, room_id, event_id) do
      depth = if recurse, do: @depth, else: 1

      rows =
        room_id
        |> descendants([event_id], depth)
        |> filter(rel_type, event_type)
        |> History.visible(room_id, who.user_id)
        |> order(dir)
        |> bounded(dir, from, to)

      {page, more?} =
        if length(rows) > limit, do: {Enum.take(rows, limit), true}, else: {rows, false}

      records = records(page)

      body = %{"chunk" => Relations.render(records, room_id, who)}
      body = if more?, do: Map.put(body, "next_batch", List.last(page).id), else: body
      body = if from && page != [], do: Map.put(body, "prev_batch", hd(page).id), else: body
      body = if recurse, do: Map.put(body, "recursion_depth", depth), else: body
      {200, body}
    end
  end

  @doc "`GET /rooms/{roomId}/threads`."
  @spec threads(Auth.t(), String.t(), map()) :: reply()
  def threads(%Auth{} = who, room_id, query) do
    with :ok <- joined(who, room_id),
         {:ok, include} <- include(query["include"]),
         {:ok, limit} <- limit(query["limit"]),
         {:ok, from} <- token(query["from"]) do
      {roots, next} = collect(who, room_id, include, from, limit, [])
      body = %{"chunk" => Enum.map(roots, &elem(&1, 0))}
      {200, if(next, do: Map.put(body, "next_batch", next), else: body)}
    end
  end

  # ── threads ─────────────────────────────────────────────────────────────

  # thread roots, newest thread activity first, until there are `limit` that
  # the reader may see (and, if asked, has taken part in)
  defp collect(who, room_id, include, from, limit, acc) do
    rows = thread_rows(room_id, from, limit + 1)

    {chunk, more?} =
      if length(rows) > limit, do: {Enum.take(rows, limit), true}, else: {rows, false}

    acc = acc ++ shown(who, room_id, include, chunk)

    cond do
      length(acc) >= limit ->
        taken = Enum.take(acc, limit)
        {taken, if(more? or length(acc) > limit, do: elem(List.last(taken), 1))}

      more? ->
        collect(who, room_id, include, elem(List.last(chunk), 1), limit, acc)

      true ->
        {acc, nil}
    end
  end

  # `{root_event_id, last activity (record ID)}`
  defp thread_rows(room_id, from, n) do
    q =
      from e in Event,
        where:
          e.room_id == ^room_id and e.kind == "timeline" and
            fragment("(?->'content'->'m.relates_to'->>'rel_type')", e.pdu) == "m.thread",
        group_by: fragment("(?->'content'->'m.relates_to'->>'event_id')", e.pdu),
        order_by: [desc: fragment("max(?::text)", e.id)],
        limit: ^n,
        select: {
          fragment("(?->'content'->'m.relates_to'->>'event_id')", e.pdu),
          fragment("max(?::text)", e.id)
        }

    q = if from, do: having(q, [e], fragment("max(?::text)", e.id) < ^from), else: q
    Repo.all(q)
  end

  defp shown(who, room_id, include, rows) do
    roots = Map.new(Store.events(Enum.map(rows, &elem(&1, 0))), &{&1.event_id, &1})

    visible =
      roots
      |> Map.values()
      |> Enum.filter(&(&1.room_id == room_id and &1.kind == "timeline"))
      |> History.visible(room_id, who.user_id)
      |> Map.new(&{&1.event_id, &1})

    records = for {root, _} <- rows, visible[root], do: visible[root]
    events = Relations.render(records, room_id, who)
    last = Map.new(rows)

    for event <- events,
        thread = get_in(event, ["unsigned", "m.relations", "m.thread"]),
        include == :all or thread["current_user_participated"],
        do: {event, last[event["event_id"]]}
  end

  # ── relations ───────────────────────────────────────────────────────────

  # the events below `parents`, down `depth` levels, as light rows
  defp descendants(room_id, parents, depth), do: descend(room_id, parents, depth, [])

  defp descend(_room_id, [], _depth, acc), do: acc
  defp descend(_room_id, _parents, 0, acc), do: acc

  defp descend(room_id, parents, depth, acc) do
    rows = room_id |> Relations.related(parents) |> Enum.take(@max_rows)
    descend(room_id, Enum.map(rows, & &1.event_id), depth - 1, acc ++ rows)
  end

  defp filter(rows, rel_type, event_type) do
    Enum.filter(
      rows,
      &((rel_type == nil or &1.rel == rel_type) and (event_type == nil or &1.type == event_type))
    )
  end

  defp order(rows, "b"), do: Enum.sort_by(rows, & &1.id, :desc)
  defp order(rows, "f"), do: Enum.sort_by(rows, & &1.id, :asc)

  # `from` is where the page starts (not included); `to` where it stops
  defp bounded(rows, "b", from, to),
    do: Enum.filter(rows, &((from == nil or &1.id < from) and (to == nil or &1.id > to)))

  defp bounded(rows, "f", from, to),
    do: Enum.filter(rows, &((from == nil or &1.id > from) and (to == nil or &1.id < to)))

  defp records(rows) do
    by_id = Map.new(Store.events(Enum.map(rows, & &1.event_id)), &{&1.event_id, &1})
    for row <- rows, by_id[row.event_id], do: by_id[row.event_id]
  end

  # ── checks ──────────────────────────────────────────────────────────────

  defp joined(%Auth{user_id: user}, room_id) do
    case Room.state(room_id) do
      {:ok, state} ->
        if get_in(state, [{"m.room.member", user}, "content", "membership"]) == "join",
          do: :ok,
          else: error(403, "M_FORBIDDEN", "You are not joined to this room")

      {:error, :not_found} ->
        error(403, "M_FORBIDDEN", "You are not joined to this room")
    end
  end

  defp parent_visible(who, room_id, event_id) do
    with %Event{room_id: ^room_id, kind: "timeline"} = record <- Store.event(event_id),
         [_] <- History.visible([record], room_id, who.user_id) do
      :ok
    else
      _ -> error(404, "M_NOT_FOUND", "Event not found.")
    end
  end

  defp dir(nil), do: {:ok, "b"}
  defp dir(d) when d in ["b", "f"], do: {:ok, d}
  defp dir(_), do: error(400, "M_INVALID_PARAM", "dir must be b or f")

  defp limit(nil), do: {:ok, @default_limit}

  defp limit(n) do
    case Integer.parse(n) do
      {n, ""} when n > 0 -> {:ok, min(n, @max_limit)}
      _ -> error(400, "M_INVALID_PARAM", "limit must be a positive number")
    end
  end

  defp token(nil), do: {:ok, nil}
  defp token(""), do: {:ok, nil}

  defp token(t) do
    case Ecto.UUID.cast(t) do
      {:ok, id} -> {:ok, id}
      :error -> error(400, "M_INVALID_PARAM", "Not a token of this server")
    end
  end

  defp bool(nil), do: {:ok, false}
  defp bool("true"), do: {:ok, true}
  defp bool("false"), do: {:ok, false}
  defp bool(_), do: error(400, "M_INVALID_PARAM", "recurse must be true or false")

  defp include(nil), do: {:ok, :all}
  defp include("all"), do: {:ok, :all}
  defp include("participated"), do: {:ok, :participated}
  defp include(_), do: error(400, "M_INVALID_PARAM", "include must be all or participated")

  defp error(status, errcode, message), do: {status, %{"errcode" => errcode, "error" => message}}
end
