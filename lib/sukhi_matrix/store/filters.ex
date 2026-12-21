# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Store.Filters do
  @moduledoc """
  The filters a user posted (`POST /user/{userId}/filter`), kept as they were
  sent: `/sync` reads `room.*.unread_thread_notifications` from one, and no
  other part of a filter is applied yet. A user keeps at most #{100} (the
  oldest are not dropped: a new one is refused).
  """

  import Ecto.Query

  alias SukhiMatrix.Repo

  defmodule Row do
    @moduledoc false
    use Ecto.Schema
    @primary_key false
    schema "matrix_filters" do
      field :user_id, :string, primary_key: true
      field :filter_id, :string, primary_key: true
      field :filter, :map
    end
  end

  @max 100

  @doc "Keep a filter: `{:ok, filter_id}` (the same filter again gives its id) or `{:error, :full}`."
  @spec put(String.t(), map()) :: {:ok, String.t()} | {:error, :full}
  def put(user_id, filter) do
    Repo.locked(fn ->
      rows = Repo.all(from f in Row, where: f.user_id == ^user_id)

      case Enum.find(rows, &(&1.filter == filter)) do
        %{filter_id: id} ->
          {:ok, id}

        nil when length(rows) >= @max ->
          {:error, :full}

        nil ->
          id = Integer.to_string(length(rows) + 1)
          Repo.insert!(%Row{user_id: user_id, filter_id: id, filter: filter})
          {:ok, id}
      end
    end)
  end

  @doc "The filter, or nil."
  @spec get(String.t(), String.t()) :: map() | nil
  def get(user_id, filter_id) do
    Repo.one(
      from f in Row, where: f.user_id == ^user_id and f.filter_id == ^filter_id, select: f.filter
    )
  end
end
