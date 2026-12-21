# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Federation.StateRes do
  @moduledoc """
  Resolving the states of the branches of a room's graph into one: state
  resolution v2 (room versions up to 11) and v2.1 (12), which is the sara
  program in sara/matrix (`SukhiMatrix.Rules.Sara`, asked as a Port).

  States that agree need no resolving, and are not sent to it. When they do
  not agree and the program is not there (`MATRIX_SARA_BIN`), the answer is
  `{:error, :no_state_resolution}`: the event is refused and the refusal is
  logged, not guessed at.
  """

  alias SukhiMatrix.Rules.Sara
  alias SukhiMatrix.Store

  require Logger

  @type state :: %{optional({String.t(), String.t()}) => map()}

  @doc "One state out of `states` (`{type, key} => pdu` each) of a room of `version`."
  @spec resolve(String.t(), [state()]) :: {:ok, state()} | {:error, term()}
  def resolve(_version, [state]), do: {:ok, state}

  def resolve(version, states) do
    if agree?(states) do
      {:ok, Enum.reduce(states, %{}, &Map.merge(&2, &1))}
    else
      ask(version, states)
    end
  end

  defp agree?(states) do
    keys = states |> Enum.flat_map(&Map.keys/1) |> Enum.uniq()

    Enum.all?(keys, fn key ->
      ids = Enum.map(states, &get_in(&1, [key, "event_id"]))
      length(Enum.uniq(ids)) == 1 and hd(ids) != nil
    end)
  end

  defp ask(_version, states) do
    if Process.whereis(Sara) do
      pdus = states |> Enum.flat_map(&Map.values/1) |> Map.new(&{&1["event_id"], &1})
      chain = pdus |> Map.keys() |> Store.auth_chain() |> Map.new(&{&1["event_id"], &1})
      events = Map.values(Map.merge(chain, pdus))

      request = %{
        "events" => events,
        "states" => for(s <- states, do: for({{t, k}, pdu} <- s, do: [t, k, pdu["event_id"]]))
      }

      case Sara.ask(request) do
        {:ok, %{"state" => triples}} ->
          by_id = Map.new(events, &{&1["event_id"], &1})
          {:ok, Map.new(triples, fn [t, k, id] -> {{t, k}, by_id[id]} end)}

        other ->
          Logger.warning("state resolution failed: #{inspect(elem(other, 0))}")
          {:error, :state_resolution_failed}
      end
    else
      Logger.warning("state resolution needed and MATRIX_SARA_BIN is not running: event refused")
      {:error, :no_state_resolution}
    end
  end
end
