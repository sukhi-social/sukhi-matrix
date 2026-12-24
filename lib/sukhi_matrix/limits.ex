# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Limits do
  @moduledoc """
  How much one user may make this server keep. The event's own limits are
  the spec's (Client-Server API, "Size limits"); the rest are ours, far
  above what a client needs. `config :sukhi_matrix, :limits` changes one.

  How often one may ask is the proxy's to limit (`SukhiMatrix.Web`).
  """

  @defaults %{
    # an event as it is sent between servers, and its `type` and `state_key`
    event_bytes: 65_536,
    field_bytes: 255,
    rooms_per_user: 1_000,
    invites_per_room: 100,
    aliases_per_room: 50,
    media_bytes_per_user: 1024 * 1024 * 1024,
    account_data_per_user: 10_000,
    push_rules_bytes: 262_144,
    # waiting from one sender for one device; past it the oldest go
    to_device_per_pair: 1_000,
    to_device_bytes: 65_536,
    one_time_keys_per_device: 1_000,
    fallback_algorithms_per_device: 10,
    # a device's keys, or a cross-signing key
    key_bytes: 65_536,
    # a filter a client posts
    filter_bytes: 16_384,
    # unread notifications kept for a user in a room; past it the oldest go
    notifications_per_room: 1_000
  }

  @spec get(atom()) :: pos_integer()
  def get(name) do
    :sukhi_matrix
    |> Application.get_env(:limits, [])
    |> Keyword.get(name, Map.fetch!(@defaults, name))
  end

  @doc "Is `value`, as JSON, no larger than the limit `name`?"
  @spec fits?(term(), atom()) :: boolean()
  def fits?(value, name), do: byte_size(JSON.encode!(value)) <= get(name)
end
