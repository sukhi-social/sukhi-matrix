# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Topics do
  @moduledoc """
  Topics: Zulip-like threads inside a Matrix room (docs/MIGRATION.md,
  "Topics"). The topic is its first message, which has `org.sukhi.topic` in
  its content; the rest are messages that relate to it as `m.thread`; its
  title is changed by an edit of the first message (`m.replace`, with the
  title in `m.new_content`).

  The index (`matrix_topics`) has a row for each first message: its title,
  last message and count. It is kept up to date in the same write as the
  events that change it (`plan/2`, for `Store.accept/3`, and `redacted/2`,
  inside `Store.redact/2`), under the stream lock, for the events we make
  and the ones other servers send. It is only an index: it can always be made
  again from the events (`rebuild/1`, `mix sukhi_matrix.topics.rebuild`), and
  one that breaks never fails the write of an event (`guarded/3`) or `/sync`.

  Not a topic: a message without `org.sukhi.topic` that does not relate to
  one (the room's general talk), a title that is blank or longer than
  #{255} characters.
  """

  import Ecto.Query

  alias SukhiMatrix.Repo
  alias SukhiMatrix.Schema.Event

  require Logger

  @max_title 255

  defmodule Row do
    @moduledoc false
    use Ecto.Schema
    @primary_key false
    schema "matrix_topics" do
      field :room_id, :string, primary_key: true
      field :root_event_id, :string, primary_key: true
      field :topic, :string
      field :topic_key, :string
      field :last_event_id, :string
      field :last_stream, Ecto.UUID
      field :last_ts, :integer
      field :last_sender, :string
      field :message_count, :integer
      field :redacted, :boolean, default: false
    end
  end

  # ── the title ───────────────────────────────────────────────────────────

  @doc """
  The title as it is compared: Unicode NFKC, lower case, no space at either
  end. The one place a title is normalised.
  """
  @spec key(String.t()) :: String.t()
  def key(title) when is_binary(title) do
    title
    |> :unicode.characters_to_nfkc_binary()
    |> String.downcase()
    |> String.trim()
  end

  @doc "Is this a title a topic may have? `{:ok, title}` (as it was given) or `:error`."
  @spec title(term()) :: {:ok, String.t()} | :error
  def title(title) when is_binary(title) do
    if String.valid?(title) and key(title) != "" and String.length(title) <= @max_title,
      do: {:ok, title},
      else: :error
  end

  def title(_), do: :error

  # ── what a message is to a topic ────────────────────────────────────────

  # {:root, title} | {:thread, root_id} | {:edit, root_id, title} | :none
  defp role(%{"type" => "m.room.message", "content" => %{} = content}) do
    case content["m.relates_to"] do
      %{"rel_type" => "m.thread", "event_id" => root} when is_binary(root) ->
        {:thread, root}

      %{"rel_type" => "m.replace", "event_id" => root} when is_binary(root) ->
        case title(get_in(content, ["m.new_content", "org.sukhi.topic"])) do
          {:ok, t} -> {:edit, root, t}
          :error -> :none
        end

      nil ->
        case title(content["org.sukhi.topic"]) do
          {:ok, t} -> {:root, t}
          :error -> :none
        end

      _ ->
        :none
    end
  end

  defp role(_), do: :none

  # ── making ──────────────────────────────────────────────────────────────

  @doc """
  What to run in the write that keeps `pdu` (functions of the repo, for
  `Store.accept/3`'s `:also`).
  """
  @spec plan(String.t(), map()) :: [(module() -> term())]
  def plan(room_id, pdu) do
    case role(pdu) do
      :none ->
        []

      role ->
        [fn repo -> guarded(repo, room_id, fn -> apply_role(repo, room_id, pdu, role) end) end]
    end
  end

  defp apply_role(repo, room_id, pdu, {:root, title}) do
    repo.insert_all(
      Row,
      [
        %{
          room_id: room_id,
          root_event_id: pdu["event_id"],
          topic: title,
          topic_key: key(title),
          last_event_id: pdu["event_id"],
          last_stream: stream_of(repo, pdu["event_id"]),
          last_ts: pdu["origin_server_ts"],
          last_sender: pdu["sender"],
          message_count: 1,
          redacted: false
        }
      ],
      on_conflict: :nothing
    )
  end

  defp apply_role(repo, room_id, pdu, {:thread, root}) do
    from(r in Row, where: r.room_id == ^room_id and r.root_event_id == ^root and not r.redacted)
    |> repo.update_all(
      inc: [message_count: 1],
      set: [
        last_event_id: pdu["event_id"],
        last_stream: stream_of(repo, pdu["event_id"]),
        last_ts: pdu["origin_server_ts"],
        last_sender: pdu["sender"]
      ]
    )
  end

  # only the sender of the first message may retitle it
  defp apply_role(repo, room_id, pdu, {:edit, root, title}) do
    sender =
      repo.one(
        from e in Event, where: e.event_id == ^root and e.room_id == ^room_id, select: e.sender
      )

    if sender == pdu["sender"] do
      from(r in Row, where: r.room_id == ^room_id and r.root_event_id == ^root and not r.redacted)
      |> repo.update_all(set: [topic: title, topic_key: key(title)])
    end
  end

  defp stream_of(repo, event_id),
    do: repo.one(from e in Event, where: e.event_id == ^event_id, select: e.id)

  @doc """
  An event is about to be redacted (`event` is the record as it was): the
  index follows, in the same write. Call it before the record is changed,
  and after, `refresh/3` of what it names (`{room_id, root}`).
  """
  @spec redacted(module(), %Event{}) :: {String.t(), String.t()} | nil
  def redacted(repo, %Event{room_id: room_id, event_id: id, pdu: pdu}) do
    guarded(repo, room_id, fn ->
      if repo.exists?(from r in Row, where: r.room_id == ^room_id and r.root_event_id == ^id) do
        from(r in Row, where: r.room_id == ^room_id and r.root_event_id == ^id)
        |> repo.update_all(set: [redacted: true])

        nil
      else
        case role(pdu) do
          {:thread, root} -> {room_id, root}
          {:edit, root, _} -> {room_id, root}
          _ -> nil
        end
      end
    end)
  end

  @doc "Make the row of a first message again from its messages (after one of them was redacted)."
  @spec refresh(module(), {String.t(), String.t()} | nil) :: :ok
  def refresh(_repo, nil), do: :ok

  def refresh(repo, {room_id, root}) do
    guarded(repo, room_id, fn -> recompute(repo, room_id, root) end)
    :ok
  end

  # The row of one first message, from the events as they are now: the first
  # message (title, from its latest edit by its sender), the messages that
  # relate to it as a thread, and the last of them.
  defp recompute(repo, room_id, root) do
    case repo.one(root_query(room_id, root)) do
      nil ->
        :ok

      %{pdu: pdu} = first ->
        case role(pdu) do
          {:root, title} -> write(repo, room_id, first, title)
          _ -> :ok
        end
    end
  end

  defp root_query(room_id, root) do
    from e in Event,
      where:
        e.room_id == ^room_id and e.event_id == ^root and e.event_type == "m.room.message" and
          e.kind == "timeline"
  end

  defp related(repo, room_id, root) do
    repo.all(
      from e in Event,
        where:
          e.room_id == ^room_id and e.event_type == "m.room.message" and e.kind == "timeline" and
            fragment("(?->'content'->'m.relates_to'->>'event_id')", e.pdu) == ^root,
        order_by: [asc: e.id]
    )
  end

  defp write(repo, room_id, first, title) do
    related = related(repo, room_id, first.event_id)
    threads = for e <- related, match?({:thread, _}, role(e.pdu)), do: e

    title =
      Enum.reduce(related, title, fn e, acc ->
        case role(e.pdu) do
          {:edit, _, t} when e.sender == first.sender -> t
          _ -> acc
        end
      end)

    last = List.last([first | threads])

    row = %{
      room_id: room_id,
      root_event_id: first.event_id,
      topic: title,
      topic_key: key(title),
      last_event_id: last.event_id,
      last_stream: last.id,
      last_ts: last.pdu["origin_server_ts"],
      last_sender: last.sender,
      message_count: 1 + length(threads)
    }

    # a first message that was redacted has no content and is not here
    repo.insert_all(Row, [Map.put(row, :redacted, false)],
      on_conflict:
        {:replace,
         [
           :topic,
           :topic_key,
           :last_event_id,
           :last_stream,
           :last_ts,
           :last_sender,
           :message_count
         ]},
      conflict_target: [:room_id, :root_event_id]
    )
  end

  # An index that fails does not fail the event: its statements run behind a
  # savepoint, and what went wrong is logged without the event.
  defp guarded(repo, room_id, fun) do
    repo.query!("SAVEPOINT topics")

    try do
      result = fun.()
      repo.query!("RELEASE SAVEPOINT topics")
      result
    rescue
      e ->
        repo.query!("ROLLBACK TO SAVEPOINT topics")
        Logger.error("topic index not updated in #{room_id}: #{inspect(e.__struct__)}")
        nil
    end
  end

  # ── making it again ─────────────────────────────────────────────────────

  @doc """
  Make the index again from the events: of one room, or (nil) of all of them.
  Gives the number of topics. A first message that was redacted has lost its
  title with its content, so it has no row (its row is `redacted` only when
  it was made while the message was redacted).
  """
  @spec rebuild(String.t() | nil) :: non_neg_integer()
  def rebuild(room_id \\ nil) do
    Repo.locked(fn ->
      scope = fn q -> if room_id, do: where(q, [e], e.room_id == ^room_id), else: q end

      from(r in Row)
      |> then(&if(room_id, do: where(&1, [r], r.room_id == ^room_id), else: &1))
      |> Repo.delete_all()

      roots =
        from(e in Event,
          where:
            e.event_type == "m.room.message" and e.kind == "timeline" and
              fragment("(?->'content'->>'org.sukhi.topic') IS NOT NULL", e.pdu) and
              fragment("(?->'content'->'m.relates_to') IS NULL", e.pdu),
          order_by: [asc: e.id]
        )
        |> scope.()
        |> Repo.all()

      for e <- roots, match?({:root, _}, role(e.pdu)) do
        write(Repo, e.room_id, e, elem(role(e.pdu), 1))
      end
      |> length()
    end)
  end

  # ── reading ─────────────────────────────────────────────────────────────

  @doc "The topics of a room, not redacted, newest message first, after `from` (a stream ID), at most `limit`."
  @spec rows(String.t(), String.t() | nil, pos_integer()) :: [%Row{}]
  def rows(room_id, from, limit) do
    q =
      from r in Row,
        where: r.room_id == ^room_id and not r.redacted,
        order_by: [desc: r.last_stream],
        limit: ^limit

    Repo.all(if from, do: where(q, [r], r.last_stream < ^from), else: q)
  end

  @doc "One topic's row, or nil."
  @spec row(String.t(), String.t()) :: %Row{} | nil
  def row(room_id, root) do
    Repo.one(
      from r in Row, where: r.room_id == ^room_id and r.root_event_id == ^root and not r.redacted
    )
  end

  @doc "The topics (by root) with the same normalised title in a room."
  @spec by_title(String.t(), String.t()) :: [%Row{}]
  def by_title(room_id, title) do
    k = key(title)
    Repo.all(from r in Row, where: r.room_id == ^room_id and r.topic_key == ^k and not r.redacted)
  end

  # TODO: past a few thousand messages in one topic, keep count, senders and
  # unread in the index; now the page's topics' messages are read from the events.
  @doc "The messages of topics: the first message and what relates to it as a thread, by root, oldest first."
  @spec messages(String.t(), [String.t()]) :: %{String.t() => [%Event{}]}
  def messages(_room_id, []), do: %{}

  def messages(room_id, roots) do
    events =
      Repo.all(
        from e in Event,
          where:
            e.room_id == ^room_id and e.event_type == "m.room.message" and e.kind == "timeline" and
              (e.event_id in ^roots or
                 fragment("(?->'content'->'m.relates_to'->>'event_id')", e.pdu) in ^roots),
          order_by: [asc: e.id]
      )

    Enum.reduce(events, Map.new(roots, &{&1, []}), fn e, acc ->
      root =
        case role(e.pdu) do
          {:thread, root} -> root
          {:root, _} -> e.event_id
          _ -> nil
        end

      if root && Map.has_key?(acc, root), do: Map.update!(acc, root, &(&1 ++ [e])), else: acc
    end)
  end
end
