# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Federation.Backfill do
  @moduledoc """
  Pull-federation (docs/MATRIX_TACCHAKA_PLAN.ja.md): a room's old events are
  not kept for ever and not fetched ahead; they are asked of another server
  of the room when a reader reaches the oldest event we have.

  `run/3` asks for the events before our oldest, from the servers of the
  room's joined users in turn, checks them (signature and hash:
  `SukhiMatrix.Federation.Check`) and keeps them as `history`: not in the
  sync stream, not in the room's state. `drop/1` lets them go again.

  Not done: checking each fetched event against the room's rules at its
  place (they are taken on the word of the servers that signed them), and
  reading history from `/messages` (`SukhiMatrix.Store.history_before/3`
  has what it needs).
  """

  alias SukhiMatrix.Federation.{Check, Client, Self}
  alias SukhiMatrix.Store

  @doc "Fetch up to `limit` events before the room's oldest; how many were new."
  @spec run(String.t(), String.t(), pos_integer()) :: {:ok, non_neg_integer()} | {:error, term()}
  def run(me, room_id, limit \\ 50) do
    with %{version: version} <- Store.room(room_id) || {:error, :not_found},
         oldest when is_map(oldest) <- Store.oldest(room_id) || {:error, :empty} do
      room_id
      |> servers()
      |> Enum.reduce_while({:error, :no_servers}, fn server, _ ->
        case ask(me, server, room_id, version, oldest, limit) do
          {:ok, _} = ok -> {:halt, ok}
          error -> {:cont, error}
        end
      end)
    end
  end

  @doc "Forget the history fetched for the room."
  @spec drop(String.t()) :: non_neg_integer()
  def drop(room_id), do: Store.drop_history(room_id)

  # the servers of the room's joined users, not us
  defp servers(room_id) do
    room_id
    |> Store.joined_users()
    |> Enum.map(&Self.domain/1)
    |> Enum.reject(&(&1 == nil or Self.hosts?(&1)))
    |> Enum.uniq()
  end

  defp ask(me, server, room_id, version, oldest, limit) do
    path = "/_matrix/federation/v1/backfill/" <> Client.seg(room_id)

    with {:ok, %{"pdus" => pdus}} when is_list(pdus) <-
           Client.get(me, server, path, %{
             "v" => [oldest["event_id"]],
             "limit" => Integer.to_string(limit)
           }) do
      checked =
        for wire <- Enum.take(pdus, limit),
            {:ok, pdu} <- [Check.event(me, version, Map.put_new(wire, "room_id", room_id))],
            pdu["room_id"] == room_id,
            do: pdu

      {:ok, length(Store.put_history(room_id, checked))}
    end
  end
end
