# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Federation.Outbox do
  @moduledoc """
  What waits to be sent to other servers, per destination and in the order
  it was made (`matrix_outbox`), and the Oban job that sends it
  (`SukhiMatrix.Federation.Sender`, one waiting job per `{origin,
  destination}`).

  An event's rows and its job are written in the same transaction as the
  event (`plan/4` gives what `SukhiMatrix.Store.accept/3` runs inside its
  write), so an event is sent if and only if it was kept.

  Who an event goes to: the servers of the users joined to the room in the
  state it leaves behind; the server of a user it removes (leave, kick,
  ban). Our own names never. An invite goes to the invited user's server
  by the invite call, not here.

  The job carries `origin` (the name we send as), so a process with several
  names sends each event as the name it was made by.

  A batch is up to 50 events and 100 ephemeral events. Once a batch has
  been put in a transaction (`claim/2` gives it its `txn`) it is sent again
  as it was until the other server has taken it: the spec has a server wait
  for an answer before it sends a different transaction.
  """

  import Ecto.Query

  alias SukhiMatrix.Federation.{Self, Sender}
  alias SukhiMatrix.Repo

  defmodule Row do
    @moduledoc false
    use Ecto.Schema
    @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
    schema "matrix_outbox" do
      field :origin, :string
      field :destination, :string
      field :kind, :string
      field :event_id, :string
      field :edu, :map
      field :expires_ms, :integer
      field :txn, :string
      field :claimed_at, :integer
    end
  end

  @max_pdus 50
  @max_edus 100
  # a batch claimed this long ago, with no answer, is taken back
  @claim_ms 60_000

  # ── writing ─────────────────────────────────────────────────────────────

  @doc """
  What to run in the write that keeps `pdu` (a function of the repo, for
  `Store.accept/3`'s `:also`): its rows for the servers of the room, except
  `exclude`, and their jobs. `state` is the room's state after it.
  """
  @spec plan(String.t(), map(), map(), [String.t()]) :: [(module() -> term())]
  def plan(_room_id, pdu, state, exclude) do
    origin = origin(pdu)

    case destinations(pdu, state) -- exclude do
      [] ->
        []

      dests ->
        [
          fn repo ->
            for dest <- dests do
              repo.insert!(%Row{
                origin: origin,
                destination: dest,
                kind: "pdu",
                event_id: pdu["event_id"]
              })

              wake!(origin, dest)
            end
          end
        ]
    end
  end

  @doc """
  Queue an ephemeral event (`edu_type`, `content`) from `origin` to
  `destinations`. `ttl_ms`: how long it is worth sending (nil: always).
  """
  @spec edu(String.t(), [String.t()], String.t(), map(), keyword()) :: :ok
  def edu(origin, destinations, edu_type, content, opts \\ []) do
    expires = if ttl = opts[:ttl_ms], do: System.system_time(:millisecond) + ttl

    dests =
      destinations |> Enum.reject(&(&1 == nil or Self.hosts?(&1))) |> Enum.uniq()

    if dests != [] do
      {:ok, _} =
        Repo.transaction(fn ->
          for dest <- dests do
            Repo.insert!(%Row{
              origin: origin,
              destination: dest,
              kind: "edu",
              edu: %{"edu_type" => edu_type, "content" => content},
              expires_ms: expires
            })

            wake!(origin, dest)
          end
        end)
    end

    :ok
  end

  # one job waiting per origin and destination; a running one finds the new
  # row when it looks again
  defp wake!(origin, dest) do
    Oban.insert!(Sender.new(%{"origin" => origin, "dest" => dest}))
  end

  @doc "The remote servers `pdu` goes to, given the state after it."
  @spec destinations(map(), map()) :: [String.t()]
  def destinations(pdu, state) do
    members =
      for {{"m.room.member", user}, %{"content" => %{"membership" => "join"}}} <- state, do: user

    # an invited user's server was asked to sign the invite: it has the event
    target =
      case pdu do
        %{"type" => "m.room.member", "content" => %{"membership" => "invite"}} -> []
        %{"type" => "m.room.member", "state_key" => user} -> [user]
        _ -> []
      end

    (members ++ target)
    |> Enum.map(&Self.domain/1)
    |> Enum.reject(&(&1 == nil or Self.hosts?(&1)))
    |> Enum.uniq()
  end

  defp origin(%{"sender" => sender}) do
    domain = Self.domain(sender)
    if domain && Self.hosts?(domain), do: domain, else: Self.default()
  end

  # ── sending ─────────────────────────────────────────────────────────────

  @doc "What waits for `destination`, oldest first."
  @spec pending(String.t()) :: [%Row{}]
  def pending(destination),
    do: Repo.all(from r in Row, where: r.destination == ^destination, order_by: r.id)

  @doc """
  Take the next batch for `{origin, destination}`: `{:ok, txn, rows}`,
  `:none`, or `:busy` (another job has one in flight). A batch that was
  taken and not acknowledged comes back as it was, with its `txn`.
  """
  @spec claim(String.t(), String.t()) :: {:ok, String.t(), [%Row{}]} | :none | :busy
  def claim(origin, destination) do
    now = System.system_time(:millisecond)

    {:ok, result} =
      Repo.transaction(fn ->
        Repo.delete_all(
          from r in Row,
            where: r.origin == ^origin and r.destination == ^destination and r.expires_ms < ^now
        )

        rows =
          Repo.all(
            from r in Row,
              where: r.origin == ^origin and r.destination == ^destination,
              order_by: r.id,
              limit: 200,
              lock: "FOR UPDATE"
          )

        pick(rows, now)
      end)

    result
  end

  defp pick([], _now), do: :none

  defp pick([first | _] = rows, now) do
    cond do
      Enum.any?(rows, &(&1.claimed_at && &1.claimed_at > now - @claim_ms)) ->
        :busy

      first.txn ->
        batch = Enum.filter(rows, &(&1.txn == first.txn))
        {:ok, first.txn, claimed(batch, first.txn, now)}

      true ->
        batch = take(rows, 0, 0, [])
        txn = txn_id(batch)
        {:ok, txn, claimed(batch, txn, now)}
    end
  end

  # in order, until a batch is full of either kind
  defp take([], _p, _e, acc), do: Enum.reverse(acc)
  defp take([%{kind: "pdu"} | _], @max_pdus, _e, acc), do: Enum.reverse(acc)
  defp take([%{kind: "edu"} | _], _p, @max_edus, acc), do: Enum.reverse(acc)
  defp take([%{kind: "pdu"} = r | rest], p, e, acc), do: take(rest, p + 1, e, [r | acc])
  defp take([r | rest], p, e, acc), do: take(rest, p, e + 1, [r | acc])

  defp claimed(batch, txn, now) do
    ids = Enum.map(batch, & &1.id)
    Repo.update_all(from(r in Row, where: r.id in ^ids), set: [txn: txn, claimed_at: now])
    Enum.map(batch, &%{&1 | txn: txn, claimed_at: now})
  end

  defp txn_id(batch) do
    ids = batch |> Enum.map(& &1.id) |> Enum.join(",")
    Base.url_encode64(:crypto.hash(:sha256, ids), padding: false)
  end

  @doc "The other server took the batch."
  @spec done([%Row{}]) :: :ok
  def done(rows) do
    ids = Enum.map(rows, & &1.id)
    Repo.delete_all(from r in Row, where: r.id in ^ids)
    :ok
  end

  @doc "The batch was not taken: it is sent again as it is."
  @spec release([%Row{}]) :: :ok
  def release(rows) do
    ids = Enum.map(rows, & &1.id)
    Repo.update_all(from(r in Row, where: r.id in ^ids), set: [claimed_at: nil])
    :ok
  end

  @doc "Stop waiting for a server that has not answered for days: what waits for it is dropped."
  @spec give_up(String.t(), String.t()) :: non_neg_integer()
  def give_up(origin, destination) do
    {n, _} =
      Repo.delete_all(from r in Row, where: r.origin == ^origin and r.destination == ^destination)

    n
  end
end
