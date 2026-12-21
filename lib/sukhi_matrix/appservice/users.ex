# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.AppService.Users do
  @moduledoc """
  The users application services made (`POST /register`), and the profile
  each keeps: an application service's user has no sukhi account, so its
  display name and picture are held here and are changed by the service.
  """

  import Ecto.Query

  alias SukhiMatrix.Repo

  defmodule Row do
    @moduledoc false
    use Ecto.Schema
    @primary_key {:user_id, :string, autogenerate: false}
    schema "matrix_appservice_users" do
      field :appservice, :string
      field :displayname, :string
      field :avatar_url, :string
      field :created_at, :utc_datetime_usec, read_after_writes: true
    end
  end

  @doc "The service that made `user_id`, or nil."
  @spec owner(String.t()) :: String.t() | nil
  def owner(user_id),
    do: Repo.one(from u in Row, where: u.user_id == ^user_id, select: u.appservice)

  @doc "Register `user_id` for `appservice`: `:ok`, or `{:error, :taken}` if it is registered already."
  @spec register(String.t(), String.t()) :: :ok | {:error, :taken}
  def register(appservice, user_id) do
    case insert(appservice, user_id) do
      1 -> :ok
      0 -> {:error, :taken}
    end
  end

  @doc "Register `user_id` if it is not yet (the service's own user)."
  @spec ensure(String.t(), String.t()) :: :ok
  def ensure(appservice, user_id) do
    _ = insert(appservice, user_id)
    :ok
  end

  defp insert(appservice, user_id) do
    {n, _} =
      Repo.insert_all(Row, [%{user_id: user_id, appservice: appservice}], on_conflict: :nothing)

    n
  end

  @doc "A user's profile (only what has a value), or nil if it is not an application service's."
  @spec profile(String.t()) :: map() | nil
  def profile(user_id) do
    case Repo.get(Row, user_id) do
      nil ->
        nil

      row ->
        for {k, v} <- [{"displayname", row.displayname}, {"avatar_url", row.avatar_url}],
            is_binary(v) and v != "",
            into: %{},
            do: {k, v}
    end
  end

  @doc "Set a profile field (`displayname`, `avatar_url`); an empty value clears it."
  @spec put_profile(String.t(), String.t(), String.t() | nil) :: :ok
  def put_profile(user_id, field, value) when field in ["displayname", "avatar_url"] do
    column = String.to_existing_atom(field)
    value = if value == "", do: nil, else: value
    Repo.update_all(from(u in Row, where: u.user_id == ^user_id), set: [{column, value}])
    :ok
  end
end
