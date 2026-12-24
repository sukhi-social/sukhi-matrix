# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Internal do
  @moduledoc """
  What only sukhi may ask of this server (`/_sukhi/v1/...`,
  docs/SUKHI_OIDC.md). `SukhiMatrix.Plug` lets nobody else in
  (`SukhiMatrix.Auth.sukhi?/1`). Each function answers `{status, body}`.

  sukhi's settings page is where a user looks after their Matrix devices and
  keys (`SukhiMatrix.AccountManagement`). sukhi proves that it is the user;
  this server keeps what was decided.

  A user is named by their localpart, and by `sub`, sukhi's own ID of the
  account, where the answer or the change is the account's: a localpart
  stays with the account that used it first (`SukhiMatrix.Accounts`), and an
  account that came to the name later is told nothing and changes nothing.
  """

  alias SukhiMatrix.{AccountManagement, Accounts}
  alias SukhiMatrix.Auth.Issuer
  alias SukhiMatrix.Client.Keys
  alias SukhiMatrix.Store.Devices, as: DeviceStore

  @type reply :: {pos_integer(), map()}

  @doc """
  `GET /_sukhi/v1/users/{localpart}?sub=`: the account's Matrix ID, the names
  the user gave their devices, and until when (ms) their cross-signing keys
  may be replaced, or null. An account that has not signed in to Matrix yet
  has the ID and nothing else.
  """
  @spec account(String.t(), String.t() | nil) :: reply()
  def account(localpart, sub) do
    case {SukhiMatrix.user_id(localpart), Accounts.holder(localpart)} do
      {nil, _} ->
        not_found()

      {user_id, nil} ->
        {200, %{"user_id" => user_id, "device_names" => %{}, "reset_until" => nil}}

      {user_id, ^sub} ->
        names = for {{_, id}, name} <- DeviceStore.names([user_id]), into: %{}, do: {id, name}

        {200,
         %{
           "user_id" => user_id,
           "device_names" => names,
           "reset_until" => AccountManagement.reset_until(user_id)
         }}

      {_user_id, _another} ->
        not_found()
    end
  end

  @doc """
  `POST /_sukhi/v1/users/{localpart}/cross_signing_reset`, `{"sub": ...}`: the
  user said yes, in settings, to replacing their cross-signing keys. Until
  when (ms). Only for an account that has signed in to Matrix: another has
  no keys to replace.
  """
  @spec approve_reset(String.t(), map()) :: reply()
  def approve_reset(localpart, body) do
    sub = body["sub"]

    with user_id when is_binary(user_id) <- SukhiMatrix.user_id(localpart),
         true <- is_binary(sub) and Accounts.holder(localpart) == sub do
      {200, %{"reset_until" => AccountManagement.approve_reset(user_id)}}
    else
      _ -> not_found()
    end
  end

  @doc """
  `DELETE /_sukhi/v1/users/{localpart}/devices/{deviceId}`: a device was signed
  out. One this server never saw is gone already.
  """
  @spec device_gone(String.t(), String.t()) :: reply()
  def device_gone(localpart, device_id) do
    case SukhiMatrix.user_id(localpart) do
      nil ->
        not_found()

      user_id ->
        :ok = Keys.device_gone(user_id, device_id)
        :ok = Issuer.forget_tokens()
        {200, %{}}
    end
  end

  defp not_found, do: {404, %{"errcode" => "M_NOT_FOUND", "error" => "No such user here"}}
end
