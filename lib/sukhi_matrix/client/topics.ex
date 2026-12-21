# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Client.Topics do
  @moduledoc """
  The topics of a room, for sukhi's own screen
  (`GET /_matrix/client/unstable/org.sukhi.topics/rooms/{roomId}/topics`,
  and `.../topics/{rootEventId}`). Not a standard endpoint, hence `unstable`.

  A topic is shown with what the reader may see of it
  (`SukhiMatrix.History`, as `/messages`): its count, senders and last
  message are those of the messages visible to them, and a topic none of
  whose messages they may read is not shown. `unread` is how many of those
  came after the reader's `m.read` or `m.read.private` receipt (the later) for the topic (its thread's receipt, or the room's, the later), not
  counting their own. Topics are newest message
  first; `next_batch` is the stream position to pass as `from`.

  Only for a room one is joined to (403), and not an encrypted one (400): the
  server cannot read the titles of those.
  """

  alias SukhiMatrix.{Auth, History, Room, Topics}
  alias SukhiMatrix.Store.Receipts

  @type reply :: {pos_integer(), map()}

  @default_limit 20
  @max_limit 100

  @doc "`GET .../topics?from=&limit=`."
  @spec list(Auth.t(), String.t(), map()) :: reply()
  def list(%Auth{} = who, room_id, query) do
    with :ok <- usable(who, room_id),
         {:ok, limit} <- limit(query["limit"]),
         {:ok, from} <- from(query["from"]) do
      read = Receipts.positions(room_id, who.user_id)
      {topics, next} = collect(who, room_id, read, from, limit, [])
      body = %{"topics" => Enum.map(topics, &elem(&1, 0))}
      {200, if(next, do: Map.put(body, "next_batch", next), else: body)}
    end
  end

  @doc "`GET .../topics/{rootEventId}`."
  @spec get(Auth.t(), String.t(), String.t()) :: reply()
  def get(%Auth{} = who, room_id, root) do
    with :ok <- usable(who, room_id) do
      read = Receipts.positions(room_id, who.user_id)

      with %Topics.Row{} = row <- Topics.row(room_id, root),
           [{topic, _}] <- shown(who, room_id, read, [row]) do
        {200, topic}
      else
        _ -> error(404, "M_NOT_FOUND", "No such topic")
      end
    end
  end

  # rows are read a page at a time, and those the reader may not see are
  # skipped, until there are `limit` or no more
  defp collect(who, room_id, read, from, limit, acc) do
    rows = Topics.rows(room_id, from, limit + 1)

    {chunk, more?} =
      if length(rows) > limit, do: {Enum.take(rows, limit), true}, else: {rows, false}

    acc = acc ++ shown(who, room_id, read, chunk)

    cond do
      length(acc) >= limit ->
        taken = Enum.take(acc, limit)
        {taken, if(more? or length(acc) > limit, do: stream(List.last(taken)))}

      more? ->
        collect(who, room_id, read, List.last(chunk).last_stream, limit, acc)

      true ->
        {acc, nil}
    end
  end

  defp stream({_topic, row}), do: row.last_stream

  # `{topic, row}` of the rows with something the reader may see
  defp shown(who, room_id, read, rows) do
    messages = Topics.messages(room_id, Enum.map(rows, & &1.root_event_id))
    all = messages |> Map.values() |> List.flatten()
    visible = all |> History.visible(room_id, who.user_id) |> MapSet.new(& &1.event_id)

    for row <- rows,
        seen = Enum.filter(messages[row.root_event_id], &(&1.event_id in visible)),
        seen != [] do
      last = List.last(seen)

      {%{
         "root_event_id" => row.root_event_id,
         "topic" => row.topic,
         "last_event_id" => last.event_id,
         "last_ts" => last.pdu["origin_server_ts"],
         "last_sender" => last.sender,
         "message_count" => length(seen),
         "senders" => seen |> Enum.map(& &1.sender) |> Enum.uniq() |> length(),
         "unread" => unread(seen, who, Receipts.position(read, row.root_event_id))
       }, row}
    end
  end

  defp unread(seen, who, read),
    do: Enum.count(seen, &(&1.sender != who.user_id and (read == nil or &1.id > read)))

  defp usable(%Auth{user_id: user}, room_id) do
    case Room.state(room_id) do
      {:ok, state} ->
        cond do
          get_in(state, [{"m.room.member", user}, "content", "membership"]) != "join" ->
            error(403, "M_FORBIDDEN", "You are not joined to this room")

          Map.has_key?(state, {"m.room.encryption", ""}) ->
            error(400, "M_INVALID_PARAM", "Topics cannot be listed in an encrypted room")

          true ->
            :ok
        end

      {:error, :not_found} ->
        error(404, "M_NOT_FOUND", "Unknown room")
    end
  end

  defp limit(nil), do: {:ok, @default_limit}

  defp limit(n) do
    case Integer.parse(n) do
      {n, ""} when n > 0 -> {:ok, min(n, @max_limit)}
      _ -> error(400, "M_INVALID_PARAM", "limit must be a positive number")
    end
  end

  defp from(nil), do: {:ok, nil}

  defp from(token) do
    case Ecto.UUID.cast(token) do
      {:ok, id} -> {:ok, id}
      :error -> error(400, "M_INVALID_PARAM", "from is not a token of this server")
    end
  end

  defp error(status, errcode, message), do: {status, %{"errcode" => errcode, "error" => message}}
end
