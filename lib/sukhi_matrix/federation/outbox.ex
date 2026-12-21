# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Federation.Outbox do
  @moduledoc """
  Who an event is to be sent to, and the jobs that send it
  (`SukhiMatrix.Federation.Sender`, one per event and server, in the Oban
  queue `federation`).

  The servers of a room are those of the users joined to it in the state
  the event leaves behind; the server of a user an event removes (leave,
  kick, ban) or invites is added. Our own names never are. The job carries
  the name we send as (`origin`), so a process with several names sends each
  event as the name it was made by.

  An event is queued after it is stored, not in the same write: if the node
  dies between the two the event is not sent. The next event to the same
  server names it in its `prev_events`, and that server asks for it
  (`get_missing_events`).
  """

  alias SukhiMatrix.Federation.{Self, Sender}

  @doc """
  Queue `pdu` of `room_id` for the servers of the room, except `exclude`
  (the server it came from, if it came from one). `state` is the room's
  state after it.
  """
  @spec sent(String.t(), map(), map(), [String.t()]) :: :ok
  def sent(room_id, pdu, state, exclude) do
    origin = origin(pdu)

    case destinations(pdu, state) -- exclude do
      [] ->
        :ok

      dests ->
        jobs =
          for dest <- dests,
              do:
                Sender.new(%{
                  "origin" => origin,
                  "dest" => dest,
                  "event_id" => pdu["event_id"],
                  "room_id" => room_id
                })

        _ = Oban.insert_all(jobs)
        :ok
    end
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
end

defmodule SukhiMatrix.Federation.Sender do
  @moduledoc """
  Sends one event to one server (`PUT /_matrix/federation/v1/send/{txnId}`).

  The transaction ID is made from the event and the two servers, so a job
  that is run again after a lost answer sends the same transaction and the
  other server answers it as before. A server that is down, or answers 5xx,
  429, or 404 (it may not have the endpoint yet), is tried again with a growing wait
  (30 s up to 6 h, 20 tries: about three days). A server that refuses
  the event (4xx, or an `error` for the event in its answer) is not tried
  again: sending the same thing will not change its mind.

  The event's content is never logged.
  """
  use Oban.Worker, queue: :federation, max_attempts: 20

  alias SukhiMatrix.Federation.Client
  alias SukhiMatrix.Store

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"origin" => me, "dest" => dest, "event_id" => event_id}}) do
    case Store.event(event_id) do
      nil ->
        {:cancel, :event_gone}

      %{pdu: pdu} ->
        txn = txn_id(me, dest, event_id)
        wire = pdu |> Map.drop(["event_id", "unsigned"])

        body = %{
          "origin" => me,
          "origin_server_ts" => System.system_time(:millisecond),
          "pdus" => [wire],
          "edus" => []
        }

        case Client.put(me, dest, "/_matrix/federation/v1/send/" <> txn, body) do
          {:ok, %{"pdus" => %{^event_id => %{"error" => error}}}} ->
            Logger.warning("#{dest} refused an event (#{inspect(error)})")
            {:cancel, :refused}

          {:ok, _} ->
            :ok

          {:error, {:status, status, _}} when status in [404, 408, 429] or status >= 500 ->
            {:error, {:status, status}}

          {:error, {:status, status, _}} ->
            Logger.warning("#{dest} answered #{status} to an event; not sent again")
            {:cancel, {:status, status}}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: min(30 * Integer.pow(2, attempt - 1), 6 * 3600)

  @doc "The transaction ID of an event sent to a server."
  @spec txn_id(String.t(), String.t(), String.t()) :: String.t()
  def txn_id(me, dest, event_id),
    do: Base.url_encode64(:crypto.hash(:sha256, [me, 0, dest, 0, event_id]), padding: false)
end
