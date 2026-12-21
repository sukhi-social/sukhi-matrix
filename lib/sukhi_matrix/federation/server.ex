# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Federation.Server do
  @moduledoc """
  The Server-Server API endpoints other servers call on us.
  `SukhiMatrix.Plug` routes here after `SukhiMatrix.Federation.Auth` has said
  which server is calling (`caller`: `origin` and `destination`, the name it
  called us by); each function answers `{status, body}`.
  """

  alias SukhiMatrix.Federation.Auth
  alias SukhiMatrix.Federation.Self
  alias SukhiMatrix.Store.Directory, as: DirStore

  @type reply :: {pos_integer(), map()}
  @type caller :: Auth.caller()

  @doc "`GET /query/directory?room_alias=`: which room an alias of ours names."
  @spec query_directory(caller(), map()) :: reply()
  def query_directory(%{destination: me}, %{"room_alias" => "#" <> _ = name}) do
    with true <- Self.domain(name) == me,
         %{room_id: room_id} <- DirStore.find_alias(name) do
      {200, %{"room_id" => room_id, "servers" => [me]}}
    else
      _ -> error(404, "M_NOT_FOUND", "Room alias #{name} not found.")
    end
  end

  def query_directory(_caller, _query),
    do: error(400, "M_INVALID_PARAM", "room_alias must be an alias")

  @doc false
  def error(status, errcode, message),
    do: {status, %{"errcode" => errcode, "error" => message}}
end
