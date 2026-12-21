# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Federation.Sender do
  @moduledoc """
  Sends what waits for one server (`SukhiMatrix.Federation.Outbox`), in
  order, in transactions of up to 50 events and 100 ephemeral events
  (`PUT /_matrix/federation/v1/send/{txnId}`), until nothing waits.

  One job waits per `{origin, destination}`; while one runs, another may be
  made and finds the first's batch in flight (`:busy`), and tries again in a
  few seconds, so a server's events never go out of order. A transaction ID
  is made from the rows in the batch, and a batch that was not taken is sent
  again as it was.

  A server that is down, or answers 5xx, 429, 408 or 404 (it may not have
  the endpoint yet) is tried again with a growing wait (30 s doubling to
  6 h, 20 tries: about three days); after the last, what waits for it is
  dropped (it asks for what it missed when we next write: `get_missing_events`).
  A batch the server refuses (another 4xx) is dropped, and an event it
  answers an `error` for is not sent again.

  The content of an event is never logged.
  """
  use Oban.Worker,
    queue: :federation,
    max_attempts: 20,
    unique: [
      period: :infinity,
      fields: [:worker, :args],
      keys: [:origin, :dest],
      states: [:available, :scheduled, :retryable]
    ]

  alias SukhiMatrix.Federation.{Client, Outbox}
  alias SukhiMatrix.Store

  require Logger

  # transactions in one run, so one busy server does not keep a worker for ever
  @batches 20

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"origin" => me, "dest" => dest}} = job),
    do: drain(me, dest, job, @batches)

  defp drain(_me, _dest, _job, 0), do: :ok

  defp drain(me, dest, job, left) do
    case Outbox.claim(me, dest) do
      :none -> :ok
      :busy -> {:snooze, 5}
      {:ok, txn, rows} -> send_batch(me, dest, job, left, txn, rows)
    end
  end

  defp send_batch(me, dest, job, left, txn, rows) do
    {pdus, edus, dead} = bodies(rows)
    Outbox.done(dead)

    if pdus == [] and edus == [] do
      Outbox.done(rows)
      drain(me, dest, job, left - 1)
    else
      body = %{
        "origin" => me,
        "origin_server_ts" => System.system_time(:millisecond),
        "pdus" => Enum.map(pdus, & &1.wire),
        "edus" => edus
      }

      case Client.put(me, dest, "/_matrix/federation/v1/send/" <> txn, body) do
        {:ok, answer} ->
          refused(dest, answer, pdus)
          Outbox.done(rows)
          drain(me, dest, job, left - 1)

        {:error, {:status, status, _}} when status in [404, 408, 429] or status >= 500 ->
          retry(me, dest, job, rows, {:status, status})

        {:error, {:status, status, _}} ->
          Logger.warning("#{dest} answered #{status} to a transaction; dropped")
          Outbox.done(rows)
          drain(me, dest, job, left - 1)

        {:error, reason} ->
          retry(me, dest, job, rows, reason)
      end
    end
  end

  # The events and ephemeral events of a batch; rows whose event is gone.
  defp bodies(rows) do
    ids = for %{kind: "pdu", event_id: id} <- rows, do: id
    events = ids |> Store.events() |> Map.new(&{&1.event_id, &1.pdu})

    {pdus, dead} =
      rows
      |> Enum.filter(&(&1.kind == "pdu"))
      |> Enum.split_with(&Map.has_key?(events, &1.event_id))

    pdus =
      for r <- pdus,
          do: %{id: r.event_id, wire: Map.drop(events[r.event_id], ["event_id", "unsigned"])}

    edus = for %{kind: "edu", edu: edu} <- rows, do: edu
    {pdus, edus, dead}
  end

  defp refused(dest, %{"pdus" => results}, pdus) when is_map(results) do
    for %{id: id} <- pdus, %{"error" => error} <- [results[id]] do
      Logger.warning("#{dest} refused an event (#{inspect(error)})")
    end

    :ok
  end

  defp refused(_dest, _answer, _pdus), do: :ok

  defp retry(me, dest, job, rows, reason) do
    Outbox.release(rows)

    if job.attempt >= job.max_attempts do
      n = Outbox.give_up(me, dest)
      Logger.warning("#{dest} has not answered for days; #{n} waiting rows dropped")
      {:cancel, reason}
    else
      {:error, reason}
    end
  end

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: min(30 * Integer.pow(2, attempt - 1), 6 * 3600)
end
