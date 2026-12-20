# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix do
  @moduledoc """
  A Matrix homeserver for sukhi, and the names it goes by.

  The server name is sukhi's domain (`MATRIX_SERVER_NAME`), so a Matrix ID
  (`@alice:sukhi.social`) reads the same as the fediverse name
  (`@alice@sukhi.social`). It goes into every ID and every signature and can
  never change afterwards.
  """

  @doc "The Matrix server name: `MATRIX_SERVER_NAME`, port included if it has one."
  @spec server_name() :: String.t()
  def server_name, do: Application.fetch_env!(:sukhi_matrix, :server_name)

  @doc """
  Where other servers reach us (`m.server` in `/.well-known/matrix/server`):
  the server name on 443, unless the name already carries a port.
  """
  @spec federation_address() :: String.t()
  def federation_address do
    name = server_name()
    if String.contains?(name, ":"), do: name, else: name <> ":443"
  end

  @doc "Where clients reach us (`m.homeserver.base_url` in `/.well-known/matrix/client`)."
  @spec client_base_url() :: String.t()
  def client_base_url, do: "https://" <> server_name()

  @doc """
  The Matrix ID of a local account (`@alice:sukhi.social`), or nil if its
  username cannot be a Matrix localpart. Local usernames are `[a-z0-9_]`, all
  of which Matrix allows, so nil means something unusual (an imported name).
  """
  @spec user_id(String.t()) :: String.t() | nil
  def user_id(username) when is_binary(username) do
    if Regex.match?(~r{\A[a-z0-9._=\-/+]+\z}, username),
      do: "@" <> username <> ":" <> server_name(),
      else: nil
  end

  @doc "Whether `user_id` names a user of this server."
  @spec local_user?(String.t()) :: boolean()
  # the whole ID, not its end: `@x:elsewhere:sukhi.social` is nobody here
  def local_user?("@" <> rest = id) do
    [localpart | _] = String.split(rest, ":", parts: 2)
    user_id(localpart) == id
  end

  def local_user?(_), do: false
end
