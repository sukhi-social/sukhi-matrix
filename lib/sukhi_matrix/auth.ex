# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.Auth do
  @moduledoc """
  Who is calling the Matrix Client-Server API: the one check at its boundary.

  The caller holds an access token from sukhi, sent as `Authorization:
  Bearer`. sukhi is asked about it (`SukhiMatrix.Auth.Issuer`), and it is
  let in when

    * sukhi says it is active (sukhi answers inactive for expired, revoked,
      and suspended or non-local accounts),
    * it is a user's (`sub` and `username`),
    * it was granted for the Matrix API (`urn:matrix:client:api:*`) and names
      exactly one device (`urn:matrix:client:device:<id>`). A Mastodon token
      of the same person is not enough: they consented to something else.

  Errors are the Client-Server API's own. When sukhi cannot be asked the
  answer is 503, never 401: a 401 would make clients sign out.
  """

  alias SukhiMatrix.Accounts
  alias SukhiMatrix.Auth.Issuer

  require Logger

  @api "urn:matrix:client:api:*"
  @device "urn:matrix:client:device:"

  @enforce_keys [:user_id, :device_id, :sub]
  defstruct [:user_id, :device_id, :sub]

  @type t :: %__MODULE__{user_id: String.t(), device_id: String.t(), sub: String.t()}
  @type error :: {:error, pos_integer(), map()}

  @spec authenticate(Plug.Conn.t()) :: {:ok, t()} | error()
  def authenticate(%Plug.Conn{} = conn) do
    with {:ok, token} <- bearer(conn),
         {:ok, claims} <- introspect(token),
         {:ok, sub, username} <- user(claims),
         {:ok, device_id} <- device(claims),
         {:ok, user_id} <- user_id(username),
         :ok <- bind(sub, username) do
      {:ok, %__MODULE__{user_id: user_id, device_id: device_id, sub: sub}}
    end
  end

  defp bearer(conn) do
    case Plug.Conn.get_req_header(conn, "authorization") do
      ["Bearer " <> token | _] when token != "" -> {:ok, String.trim(token)}
      _ -> error(401, "M_MISSING_TOKEN", "Missing access token")
    end
  end

  @doc """
  Is the caller sukhi? For what only sukhi may tell this server: HTTP Basic
  with the client ID and secret the two share.
  """
  @spec sukhi?(Plug.Conn.t()) :: boolean()
  def sukhi?(%Plug.Conn{} = conn) do
    oidc = Application.fetch_env!(:sukhi_matrix, :oidc)

    case Plug.BasicAuth.parse_basic_auth(conn) do
      {id, secret} ->
        Plug.Crypto.secure_compare(
          id <> ":" <> secret,
          oidc[:client_id] <> ":" <> oidc[:client_secret]
        )

      :error ->
        false
    end
  end

  # Introspection does not say why a token is inactive. `soft_logout` has the
  # client refresh or sign in again without throwing away its keys.
  defp introspect(token) do
    case Issuer.introspect(token) do
      {:ok, %{"active" => true} = claims} ->
        {:ok, claims}

      {:ok, _inactive} ->
        error(401, "M_UNKNOWN_TOKEN", "Unknown or expired access token", %{"soft_logout" => true})

      {:error, reason} ->
        Logger.error("cannot ask sukhi about a token: #{inspect(reason)}")
        error(503, "M_UNKNOWN", "Sign-in cannot be checked right now")
    end
  end

  defp user(%{"sub" => sub, "username" => username}) when is_binary(sub) and is_binary(username),
    do: {:ok, sub, username}

  defp user(_), do: error(401, "M_UNKNOWN_TOKEN", "This token is not a user's")

  defp device(%{"scope" => scope}) when is_binary(scope) do
    scopes = String.split(scope)

    case {@api in scopes, for(@device <> id <- scopes, id != "", do: id)} do
      {true, [id]} -> {:ok, id}
      _ -> not_for_matrix()
    end
  end

  defp device(_), do: not_for_matrix()

  defp not_for_matrix,
    do: error(403, "M_FORBIDDEN", "This token was not granted for the Matrix API and one device")

  defp user_id(username) do
    case SukhiMatrix.user_id(username) do
      nil -> error(403, "M_FORBIDDEN", "This account's name cannot be a Matrix ID")
      id -> {:ok, id}
    end
  end

  defp bind(sub, localpart) do
    case Accounts.bind(sub, localpart) do
      :ok ->
        :ok

      {:error, :conflict} ->
        error(403, "M_FORBIDDEN", "This Matrix ID belongs to another account")
    end
  end

  defp error(status, errcode, message, extra \\ %{}),
    do: {:error, status, Map.merge(%{"errcode" => errcode, "error" => message}, extra)}
end
