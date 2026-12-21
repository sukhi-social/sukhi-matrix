# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.Repo do
  use Ecto.Repo, otp_app: :sukhi_matrix, adapter: Ecto.Adapters.Postgres

  # "smx" + "stream": any fixed number that nothing else in this database uses.
  @stream_lock 0x736D78_73747265

  @doc """
  Run `fun` in a transaction holding the stream lock. Every write that takes a
  place in the sync stream (a UUIDv7 record ID or `stream`) makes that place
  and commits under this lock, so places are committed in their order: once
  `horizon/0` has returned, nothing older than it can still appear. It is one
  lock for the whole server, and so the writes go one at a time.
  """
  @spec locked((-> result)) :: result when result: term()
  def locked(fun) do
    {:ok, result} =
      transaction(fn ->
        take_stream_lock(__MODULE__)
        fun.()
      end)

    result
  end

  @doc "The place in the stream up to which everything is committed: what `/sync` reads up to."
  @spec horizon() :: String.t()
  def horizon, do: locked(fn -> Ecto.UUID.generate(version: 7, precision: :monotonic) end)

  defp take_stream_lock(repo), do: repo.query!("SELECT pg_advisory_xact_lock($1)", [@stream_lock])

  @typedoc "One changeset to insert or update, under a name unique in its batch."
  @type step ::
          {:insert | :update, {term(), Ecto.Changeset.t()}}
          | {:run, {term(), (module() -> term())}}

  @doc "Write all the steps in one transaction, or none of them, under the stream lock."
  @spec write_batch([step()]) :: {:ok, map()} | {:error, term(), term()}
  def write_batch(steps) do
    lock =
      Ecto.Multi.run(Ecto.Multi.new(), :stream_lock, fn repo, _ ->
        {:ok, take_stream_lock(repo)}
      end)

    multi =
      Enum.reduce(steps, lock, fn
        {:insert, {name, changeset}}, multi ->
          Ecto.Multi.insert(multi, name, changeset)

        {:update, {name, changeset}}, multi ->
          Ecto.Multi.update(multi, name, changeset)

        {:run, {name, fun}}, multi ->
          Ecto.Multi.run(multi, name, fn repo, _ -> {:ok, fun.(repo)} end)
      end)

    case transaction(multi) do
      {:ok, done} -> {:ok, done}
      {:error, name, what, _done} -> {:error, name, what}
    end
  end
end
