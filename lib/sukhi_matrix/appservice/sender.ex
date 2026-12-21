# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.AppService.Sender do
  @moduledoc """
  Sends what waits for one application service
  (`SukhiMatrix.AppService.Outbox`), in order, in transactions of up to 100
  events (`PUT {url}/_matrix/app/v1/transactions/{txnId}`, the service's
  `hs_token` as the bearer), until nothing waits.

  One job waits per service; while one runs, another may be made and finds the
  first's batch in flight (`:busy`) and tries again in a few seconds, so a
  service's events never go out of order. A batch that was not taken is sent
  again as it was: the same transaction ID.

  Anything but 200 is a failure: it is recorded (`attempts`, `last_error` on
  the rows, and a log line with the status, never a body or a token) and the
  job is tried again with a growing wait (30 s doubling to 6 h, 20 tries:
  about three days). After the last, what waits is dropped and a line says so.
  """
  use Oban.Worker,
    queue: :appservice,
    max_attempts: 20,
    unique: [
      period: :infinity,
      fields: [:worker, :args],
      keys: [:appservice],
      states: [:available, :scheduled, :retryable]
    ]

  alias SukhiMatrix.{AppService, Client, Store}
  alias SukhiMatrix.AppService.{Outbox, Registration}
  alias SukhiMatrix.AppService.Client, as: ServiceClient

  require Logger

  @batches 20

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"appservice" => id}} = job) do
    case AppService.get(id) do
      %Registration{url: url} = reg when is_binary(url) ->
        drain(reg, job, @batches)

      _ ->
        # a registration that is gone, or has no URL: nothing can be sent
        n = Outbox.give_up(id)

        if n > 0,
          do: Logger.warning("appservice #{id} is not set up to be sent to; #{n} rows dropped")

        :ok
    end
  end

  defp drain(_reg, _job, 0), do: :ok

  defp drain(reg, job, left) do
    case Outbox.claim(reg.id) do
      :none -> :ok
      :busy -> {:snooze, 5}
      {:ok, txn, rows} -> send_batch(reg, job, left, txn, rows)
    end
  end

  defp send_batch(reg, job, left, txn, rows) do
    {events, dead} = bodies(rows)
    Outbox.done(dead)

    if events == [] do
      Outbox.done(rows)
      drain(reg, job, left - 1)
    else
      case ServiceClient.put(reg, "/transactions/" <> txn, %{"events" => events}) do
        {:ok, 200, _} ->
          Outbox.done(rows)
          drain(reg, job, left - 1)

        {:ok, status, _} ->
          retry(reg, job, rows, "status #{status}")

        {:error, reason} ->
          retry(reg, job, rows, to_string(reason))
      end
    end
  end

  # the events of the batch as clients see them; rows whose event is gone
  defp bodies(rows) do
    events = rows |> Enum.map(& &1.event_id) |> Store.events() |> Map.new(&{&1.event_id, &1})
    {live, dead} = Enum.split_with(rows, &Map.has_key?(events, &1.event_id))
    {Enum.map(live, &Client.client_event(events[&1.event_id])), dead}
  end

  defp retry(reg, job, rows, why) do
    Outbox.release(rows, why)

    Logger.warning(
      "appservice #{reg.id}: a transaction was not taken (#{why}), try #{job.attempt}"
    )

    if job.attempt >= job.max_attempts do
      n = Outbox.give_up(reg.id)
      Logger.warning("appservice #{reg.id} has not answered for days; #{n} waiting rows dropped")
      {:cancel, why}
    else
      {:error, why}
    end
  end

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: min(30 * Integer.pow(2, attempt - 1), 6 * 3600)
end
