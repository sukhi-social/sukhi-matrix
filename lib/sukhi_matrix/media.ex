# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.Media do
  @moduledoc """
  The one door to the files of this server: what is known of each
  (`SukhiMatrix.Schema.Media`, in the database) and its bytes
  (`SukhiMatrix.Media.Storage`). A file never changes once stored.

  A file's ID is random: knowing it is what names the file, and it says
  nothing of who sent it.
  """

  import Ecto.Query, only: [from: 2]

  alias SukhiMatrix.Auth.Issuer
  alias SukhiMatrix.Limits
  alias SukhiMatrix.Media.{Scrub, Storage}
  alias SukhiMatrix.Repo
  alias SukhiMatrix.Schema

  @max_bytes 8 * 1024 * 1024
  @unknown_type "application/octet-stream"

  @doc "The largest file taken."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc """
  Store `user_id`'s file. An image loses its Exif and other metadata first
  (where the picture was taken, on what), whoever sent it.
  """
  @spec store(String.t(), binary(), String.t() | nil, String.t() | nil, String.t() | nil) ::
          {:ok, String.t()} | {:error, term()}
  def store(user_id, bytes, content_type, filename, source_url \\ nil) do
    type = content_type(content_type)
    # by what the bytes are, not by what the client calls them
    bytes = Scrub.scrub(bytes)
    media_id = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

    # One at a time per user, so uploads at once cannot each pass the quota.
    # Bytes first: a record always has its file.
    result =
      Repo.transaction(fn ->
        Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", ["media:" <> user_id])

        with :ok <- room_for(user_id, byte_size(bytes)),
             :ok <- Storage.put(media_id, bytes),
             {:ok, _} <- insert(media_id, user_id, type, filename, bytes, source_url) do
          media_id
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case result do
      {:ok, media_id} -> {:ok, media_id}
      {:error, reason} -> {:error, reason}
    end
  end

  defp insert(media_id, user_id, type, filename, bytes, source_url) do
    attrs = %{
      media_id: media_id,
      user_id: user_id,
      content_type: type,
      filename: filename(filename),
      size: byte_size(bytes),
      source_url: source_url
    }

    Repo.insert(Schema.Media.changeset(%Schema.Media{}, attrs))
  end

  defp room_for(user_id, size) do
    used =
      Repo.aggregate(from(m in Schema.Media, where: m.user_id == ^user_id), :sum, :size) || 0

    if Decimal.to_integer(Decimal.new(used)) + size <= Limits.get(:media_bytes_per_user),
      do: :ok,
      else: {:error, :quota}
  end

  @doc """
  The ID of `user_id`'s copy of the file at `url` on sukhi, made the first
  time: a sukhi upload never changes, so one copy serves.
  """
  @spec copy(String.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def copy(user_id, url) do
    query =
      from m in Schema.Media, where: m.source_url == ^url and m.user_id == ^user_id, limit: 1

    case Repo.one(query) do
      %{media_id: media_id} ->
        {:ok, media_id}

      nil ->
        with {:ok, bytes, type} <- Issuer.file(url),
             true <- byte_size(bytes) in 1..@max_bytes || {:error, :size} do
          store(user_id, bytes, type, Path.basename(URI.parse(url).path || ""), url)
        end
    end
  end

  @doc "A file's record and bytes."
  @spec fetch(String.t()) :: {:ok, %Schema.Media{}, binary()} | {:error, :not_found | term()}
  def fetch(media_id) do
    with true <- media_id =~ ~r/\A[A-Za-z0-9_-]{1,64}\z/,
         %Schema.Media{} = record <- Repo.get_by(Schema.Media, media_id: media_id),
         {:ok, bytes} <- Storage.get(media_id) do
      {:ok, record, bytes}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :not_found}
    end
  end

  # What the client says the file is, if it is shaped like a type at all.
  defp content_type(value) when is_binary(value) do
    type = value |> String.split(";") |> hd() |> String.trim() |> String.downcase()

    if byte_size(type) <= 127 and type =~ ~r"\A[a-z0-9.+_-]+/[a-z0-9.+_-]+\z",
      do: type,
      else: @unknown_type
  end

  defp content_type(_), do: @unknown_type

  defp filename(name) when is_binary(name) do
    if String.valid?(name) and not String.contains?(name, <<0>>) do
      case name |> Path.basename() |> String.slice(0, 255) do
        "" -> nil
        name -> name
      end
    end
  end

  defp filename(_), do: nil
end
