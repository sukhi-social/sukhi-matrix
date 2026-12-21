# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Client.Profile do
  @moduledoc """
  Profiles (Client-Server API, "Profiles"): a user of this server's Matrix
  name is their sukhi account's display name, and their picture its avatar.
  There is one profile, the sukhi one (`SukhiMatrix.Auth.Issuer.profile/1`),
  so it is changed in sukhi and not here: the capabilities say so
  (`m.set_displayname` off), and a `PUT` is refused.

  An `mxc://` URI names a file of this server, so the avatar is copied into
  the media store the first time it is seen (`SukhiMatrix.Media.copy/2`).

  Until federation, only users of this server have a profile here; anyone
  else is not found. A suspended or deleted account has none either.
  """

  alias SukhiMatrix.{AppService, Auth}
  alias SukhiMatrix.Auth.Issuer
  alias SukhiMatrix.Media

  @type reply :: {pos_integer(), map()}

  @fields ["displayname", "avatar_url"]

  @doc "`GET /profile/{userId}`, or one field of it (`displayname`, `avatar_url`)."
  @spec get(Auth.t(), String.t(), String.t() | nil) :: reply()
  def get(%Auth{}, user_id, which \\ nil) do
    _ = if SukhiMatrix.local_user?(user_id), do: AppService.ensure_user(user_id)

    case {profile_of(user_id), which} do
      {{:error, :not_found}, _} -> error(404, "M_NOT_FOUND", "No such user here")
      {{:error, _}, _} -> error(503, "M_UNKNOWN", "Profiles cannot be read right now")
      {{:ok, profile}, nil} -> {200, profile}
      {{:ok, profile}, f} when f in @fields -> one(profile, f)
      _ -> error(404, "M_NOT_FOUND", "No such profile field")
    end
  end

  @doc """
  `PUT /profile/{userId}/{field}`: the name is changed in sukhi, not here. An
  application service's user has no sukhi account: its service sets it.
  """
  @spec put(Auth.t(), String.t(), String.t(), map()) :: reply()
  def put(who, user_id, field, body \\ %{})

  def put(%Auth{user_id: user_id, appservice: service}, user_id, field, body)
      when is_binary(service) and field in @fields do
    case body[field] do
      value when is_binary(value) and byte_size(value) <= 1024 ->
        :ok = AppService.Users.put_profile(user_id, field, value)
        {200, %{}}

      _ ->
        error(400, "M_BAD_JSON", "#{field} must be a string")
    end
  end

  def put(%Auth{user_id: user_id}, user_id, _field, _body),
    do: error(403, "M_FORBIDDEN", "Change your name and picture in sukhi's own settings")

  def put(%Auth{}, _user_id, _field, _body), do: error(403, "M_FORBIDDEN", "Not your profile")

  # a user of another server is asked of that server
  defp profile_of(user_id) do
    domain = SukhiMatrix.Federation.Self.domain(user_id)

    if domain && not SukhiMatrix.Federation.Self.hosts?(domain) do
      case SukhiMatrix.Federation.Query.profile(SukhiMatrix.Federation.Self.default(), user_id) do
        {:ok, profile} -> {:ok, profile}
        {:error, :not_found} -> {:error, :not_found}
        {:error, _} -> {:error, :unreachable}
      end
    else
      profile(user_id)
    end
  end

  @doc "What a local user's profile holds. Only what has a value is in it."
  @spec profile(String.t()) :: {:ok, map()} | {:error, :not_found | term()}
  def profile(user_id) do
    case AppService.Users.profile(user_id) do
      nil -> sukhi_profile(user_id)
      profile -> {:ok, profile}
    end
  end

  defp sukhi_profile(user_id) do
    with true <- SukhiMatrix.local_user?(user_id),
         "@" <> rest <- user_id,
         [username, _server] <- String.split(rest, ":", parts: 2),
         {:ok, account} <- Issuer.profile(username) do
      fields = [
        {"displayname", account["display_name"]},
        {"avatar_url", avatar(user_id, account["avatar_url"])}
      ]

      {:ok, for({k, v} <- fields, is_binary(v) and v != "", into: %{}, do: {k, v})}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :not_found}
    end
  end

  @doc """
  What a user's own join carries. A join does not wait on the profile: if
  sukhi cannot be asked, it carries nothing.
  """
  @spec own(Auth.t()) :: map()
  def own(%Auth{user_id: user_id}) do
    case profile(user_id) do
      {:ok, profile} -> profile
      {:error, _} -> %{}
    end
  end

  # a picture that cannot be copied is left out, not an error
  defp avatar(user_id, url) when is_binary(url) do
    case Media.copy(user_id, url) do
      {:ok, media_id} -> "mxc://" <> SukhiMatrix.server_name() <> "/" <> media_id
      {:error, _} -> nil
    end
  end

  defp avatar(_, _), do: nil

  # A field the user has not set is not found (the spec).
  defp one(profile, f) do
    case Map.fetch(profile, f) do
      {:ok, value} -> {200, %{f => value}}
      :error -> error(404, "M_NOT_FOUND", "#{f} is not set")
    end
  end

  defp error(status, errcode, message), do: {status, %{"errcode" => errcode, "error" => message}}
end
