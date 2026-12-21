# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Federation.Query do
  @moduledoc """
  Asking another server about a name of its own: a room alias
  (`GET /query/directory`) or a user's profile (`GET /query/profile`).
  """

  alias SukhiMatrix.Federation.{Client, Self}

  @doc "The room a remote alias names, and the servers to join it through."
  @spec directory(String.t(), String.t()) ::
          {:ok, String.t(), [String.t()]} | {:error, :not_found | term()}
  def directory(me, "#" <> _ = room_alias) do
    with server when is_binary(server) <- Self.domain(room_alias) || {:error, :not_found},
         {:ok, %{"room_id" => "!" <> _ = room_id} = body} <-
           Client.get(me, server, "/_matrix/federation/v1/query/directory", %{
             "room_alias" => room_alias
           }) do
      servers = for s <- List.wrap(body["servers"]), is_binary(s), do: s
      {:ok, room_id, Enum.uniq(servers ++ [server])}
    else
      {:error, {:status, 404, _}} -> {:error, :not_found}
      {:ok, _} -> {:error, :bad_response}
      {:error, _} = error -> error
    end
  end

  @doc "A remote user's profile (only `displayname` and `avatar_url`)."
  @spec profile(String.t(), String.t()) :: {:ok, map()} | {:error, :not_found | term()}
  def profile(me, "@" <> _ = user_id) do
    with server when is_binary(server) <- Self.domain(user_id) || {:error, :not_found},
         {:ok, %{} = body} <-
           Client.get(me, server, "/_matrix/federation/v1/query/profile", %{"user_id" => user_id}) do
      {:ok, Map.take(body, ["displayname", "avatar_url"])}
    else
      {:error, {:status, 404, _}} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end
end
