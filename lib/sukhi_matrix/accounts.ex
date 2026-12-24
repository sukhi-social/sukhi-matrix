# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.Accounts do
  @moduledoc """
  Which sukhi account holds which Matrix localpart. A Matrix ID is in every
  event its owner signs, so the first account to use a localpart keeps it:
  a name that sukhi later gives to someone else does not hand them the rooms.
  """

  import Ecto.Query

  alias SukhiMatrix.Repo
  alias SukhiMatrix.Schema.Account

  @doc "Bind `sub` to `localpart`, or confirm that it already is."
  @spec bind(String.t(), String.t()) :: :ok | {:error, :conflict}
  def bind(sub, localpart) when is_binary(sub) and is_binary(localpart) do
    case find(sub) do
      ^localpart ->
        :ok

      nil ->
        {:ok, _} =
          Repo.insert(%Account{sub: sub, localpart: localpart}, on_conflict: :nothing)

        if find(sub) == localpart, do: :ok, else: {:error, :conflict}

      _other ->
        {:error, :conflict}
    end
  end

  @doc "The `sub` of the sukhi account that holds this localpart, or nil."
  @spec holder(String.t()) :: String.t() | nil
  def holder(localpart),
    do: Repo.one(from a in Account, where: a.localpart == ^localpart, select: a.sub)

  @doc "Does a sukhi account hold this localpart?"
  @spec localpart_taken?(String.t()) :: boolean()
  def localpart_taken?(localpart),
    do: Repo.exists?(from a in Account, where: a.localpart == ^localpart)

  defp find(sub), do: Repo.one(from a in Account, where: a.sub == ^sub, select: a.localpart)
end
