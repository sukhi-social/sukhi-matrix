# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.Repo do
  use Ecto.Repo, otp_app: :sukhi_matrix, adapter: Ecto.Adapters.Postgres

  @typedoc "One changeset to insert or update, under a name unique in its batch."
  @type step :: {:insert | :update, {term(), Ecto.Changeset.t()}}

  @doc "Write all the steps in one transaction, or none of them."
  @spec write_batch([step()]) :: {:ok, map()} | {:error, term(), term()}
  def write_batch(steps) do
    multi =
      Enum.reduce(steps, Ecto.Multi.new(), fn
        {:insert, {name, changeset}}, multi -> Ecto.Multi.insert(multi, name, changeset)
        {:update, {name, changeset}}, multi -> Ecto.Multi.update(multi, name, changeset)
      end)

    case transaction(multi) do
      {:ok, done} -> {:ok, done}
      {:error, name, what, _done} -> {:error, name, what}
    end
  end
end
