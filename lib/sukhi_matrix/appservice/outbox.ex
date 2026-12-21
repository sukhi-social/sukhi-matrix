# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.AppService.Outbox do
  @moduledoc """
  The events that wait to be sent to application services, per service and in
  the order they were made (`matrix_appservice_outbox`), and the Oban job
  that sends them (`SukhiMatrix.AppService.Sender`, one waiting job per
  service).

  A row is written in the same transaction as its event (`plan/3` gives what
  `SukhiMatrix.Store.accept/3` runs inside its write), so an event is sent
  if and only if it was kept.

  A service is sent an event of a room when
    * the sender, or the user a membership event is about, is in its user
      namespace;
    * a user of its namespace is joined or invited in the room (in the state the
      event leaves behind);
    * the room's ID is in its room namespace;
    * the room has an alias in its alias namespace (an alias made, or the
      room's `m.room.canonical_alias`).
  Events that are not in the room's timeline (outliers, soft-failed, history)
  are not sent: `plan/3` is called for the ones that are.

  A batch is up to 100 events. Once a batch has a `txn` it is sent again as it
  was until the service has answered 200.
  """

  import Ecto.Query

  alias SukhiMatrix.AppService
  alias SukhiMatrix.AppService.{Registration, Sender}
  alias SukhiMatrix.Repo
  alias SukhiMatrix.Store.Directory, as: DirStore

  defmodule Row do
    @moduledoc false
    use Ecto.Schema
    @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
    schema "matrix_appservice_outbox" do
      field :appservice, :string
      field :event_id, :string
      field :txn, :string
      field :claimed_at, :integer
      field :attempts, :integer, default: 0
      field :last_error, :string
    end
  end

  @max_events 100
  @claim_ms 60_000

  # ── writing ─────────────────────────────────────────────────────────────

  @doc """
  What to run in the write that keeps `pdu` (functions of the repo, for
  `Store.accept/3`'s `:also`): a row and a job for each service the event
  goes to. `state` is the room's state after it.
  """
  @spec plan(String.t(), map(), map()) :: [(module() -> term())]
  def plan(room_id, pdu, state) do
    case for reg <- AppService.all(),
             reg.url != nil,
             interested?(reg, room_id, pdu, state),
             do: reg.id do
      [] ->
        []

      ids ->
        [
          fn repo ->
            for id <- ids do
              repo.insert!(%Row{appservice: id, event_id: pdu["event_id"]})
              Oban.insert!(Sender.new(%{"appservice" => id}))
            end
          end
        ]
    end
  end

  @doc "Does the service want this event?"
  @spec interested?(Registration.t(), String.t(), map(), map()) :: boolean()
  def interested?(reg, room_id, pdu, state) do
    user? = &Registration.match?(reg, :users, &1)

    user?.(pdu["sender"] || "") or
      (is_binary(pdu["state_key"]) and pdu["type"] == "m.room.member" and user?.(pdu["state_key"])) or
      Registration.match?(reg, :rooms, room_id) or
      member?(reg, state) or
      alias?(reg, room_id, state)
  end

  defp member?(reg, state) do
    reg.users != [] and
      Enum.any?(state, fn
        {{"m.room.member", user}, %{"content" => %{"membership" => m}}}
        when m in ["join", "invite"] ->
          Registration.match?(reg, :users, user)

        _ ->
          false
      end)
  end

  defp alias?(%{aliases: []}, _room_id, _state), do: false

  defp alias?(reg, room_id, state) do
    canonical =
      case state[{"m.room.canonical_alias", ""}] do
        %{"content" => c} ->
          [c["alias"] | List.wrap(c["alt_aliases"])]

        _ ->
          []
      end

    (canonical ++ DirStore.aliases(room_id))
    |> Enum.any?(&(is_binary(&1) and Registration.match?(reg, :aliases, &1)))
  end

  # ── sending ─────────────────────────────────────────────────────────────

  @doc "What waits for the service, oldest first."
  @spec pending(String.t()) :: [%Row{}]
  def pending(appservice),
    do: Repo.all(from r in Row, where: r.appservice == ^appservice, order_by: r.id)

  @doc """
  Take the next batch for the service: `{:ok, txn, rows}`, `:none`, or `:busy`
  (another job has one in flight). A batch that was taken and not
  acknowledged comes back as it was, with its `txn`.
  """
  @spec claim(String.t()) :: {:ok, String.t(), [%Row{}]} | :none | :busy
  def claim(appservice) do
    now = System.system_time(:millisecond)

    {:ok, result} =
      Repo.transaction(fn ->
        rows =
          Repo.all(
            from r in Row,
              where: r.appservice == ^appservice,
              order_by: r.id,
              limit: 300,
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
        batch = Enum.take(rows, @max_events)
        txn = txn_id(batch)
        {:ok, txn, claimed(batch, txn, now)}
    end
  end

  defp claimed(batch, txn, now) do
    ids = Enum.map(batch, & &1.id)
    Repo.update_all(from(r in Row, where: r.id in ^ids), set: [txn: txn, claimed_at: now])
    Enum.map(batch, &%{&1 | txn: txn, claimed_at: now})
  end

  # the same batch is the same transaction, however often it is sent
  defp txn_id(batch) do
    ids = batch |> Enum.map(& &1.id) |> Enum.join(",")
    Base.url_encode64(:crypto.hash(:sha256, ids), padding: false)
  end

  @doc "The service took the batch."
  @spec done([%Row{}]) :: :ok
  def done(rows) do
    ids = Enum.map(rows, & &1.id)
    Repo.delete_all(from r in Row, where: r.id in ^ids)
    :ok
  end

  @doc "The batch was not taken (`why`: a short word): it is sent again as it is."
  @spec release([%Row{}], String.t()) :: :ok
  def release(rows, why) do
    ids = Enum.map(rows, & &1.id)

    Repo.update_all(from(r in Row, where: r.id in ^ids),
      set: [claimed_at: nil, last_error: why],
      inc: [attempts: 1]
    )

    :ok
  end

  @doc "Stop waiting for a service that has not answered for days: what waits is dropped."
  @spec give_up(String.t()) :: non_neg_integer()
  def give_up(appservice) do
    {n, _} = Repo.delete_all(from r in Row, where: r.appservice == ^appservice)
    n
  end
end
