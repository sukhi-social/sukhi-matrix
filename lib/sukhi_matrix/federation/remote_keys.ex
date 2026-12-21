# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Federation.RemoteKeys do
  @moduledoc """
  The signing keys of other servers: fetched from the server itself
  (`GET /_matrix/key/v2/server`), checked, kept until they run out.

  A key document is taken only if it names the server it was asked of and is
  signed by one of its own `verify_keys`; its `valid_until_ts` is cut to seven
  days from now. A server's document is read again when it has run out, or
  when a key we do not have is asked for (at most once a minute, so a
  stranger cannot make us fetch in a loop).

  Notary servers (`/_matrix/key/v2/query`) are not asked yet.

  https://spec.matrix.org/v1.16/server-server-api/#retrieving-server-keys
  """

  import Ecto.Query, only: [from: 2]

  alias Polyjuice.Util.{Ed25519, JSON}
  alias SukhiMatrix.Federation.Transport
  alias SukhiMatrix.Repo

  defmodule Row do
    @moduledoc false
    use Ecto.Schema
    @primary_key {:id, Ecto.UUID, autogenerate: [version: 7, precision: :monotonic]}
    schema "matrix_remote_keys" do
      field :server_name, :string
      field :document, :map
      field :valid_until_ts, :integer
      field :fetched_at, :integer
    end
  end

  @max_valid_ms 7 * 24 * 60 * 60 * 1000
  @refetch_ms 60_000

  @typedoc "`:now` for a request; the event's `origin_server_ts` for an event."
  @type at :: :now | integer()

  @doc """
  The public key (unpadded base64) of `server` for `key_id`, good `at`.
  `strict`: the key must have been valid then (`valid_until_ts` not past it;
  room versions 5 and later), else only that it was ever the server's.
  `me` is the name we ask as.
  """
  @spec get(String.t(), String.t(), String.t(), at(), boolean()) ::
          {:ok, String.t()} | {:error, term()}
  def get(me, server, key_id, at \\ :now, strict \\ true) do
    now = now()
    row = row(server)

    row =
      cond do
        row == nil ->
          refresh(me, server, row)

        at == :now and row.valid_until_ts < now ->
          refresh(me, server, row)

        usable(row, key_id, at, strict) == :error and row.fetched_at < now - @refetch_ms ->
          refresh(me, server, row)

        true ->
          row
      end

    case row do
      nil ->
        {:error, :keys_unavailable}

      row ->
        case usable(row, key_id, at, strict) do
          {:ok, key} ->
            if at == :now and row.valid_until_ts < now,
              do: {:error, :key_expired},
              else: {:ok, key}

          :error ->
            {:error, :unknown_key}
        end
    end
  end

  defp usable(row, key_id, at, strict) do
    doc = row.document
    ts = if at == :now, do: now(), else: at

    case {doc["verify_keys"][key_id], doc["old_verify_keys"][key_id]} do
      {%{"key" => key}, _} when is_binary(key) ->
        if at == :now or not strict or row.valid_until_ts >= ts, do: {:ok, key}, else: :error

      {_, %{"key" => key, "expired_ts" => expired}} when is_binary(key) and is_integer(expired) ->
        if at != :now and (not strict or expired >= ts), do: {:ok, key}, else: :error

      _ ->
        :error
    end
  end

  defp row(server), do: Repo.one(from r in Row, where: r.server_name == ^server)

  # The row after asking: the new one, or the old one when the server does
  # not answer (an event of the past is still checked by it).
  defp refresh(me, server, old) do
    case fetch(me, server) do
      {:ok, doc} ->
        attrs = %{document: doc, valid_until_ts: doc["valid_until_ts"], fetched_at: now()}

        case old do
          nil ->
            Repo.insert!(struct(Row, Map.put(attrs, :server_name, server)),
              on_conflict: {:replace, [:document, :valid_until_ts, :fetched_at]},
              conflict_target: :server_name,
              returning: true
            )

          old ->
            old |> Ecto.Changeset.change(attrs) |> Repo.update!()
        end

      {:error, _} ->
        # remember that we asked, so a dead server is not asked again at once
        case old do
          nil -> nil
          old -> old |> Ecto.Changeset.change(fetched_at: now()) |> Repo.update!()
        end
    end
  end

  @doc "Ask `server` for its key document, and check it."
  @spec fetch(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def fetch(me, server) do
    request = %{
      method: "GET",
      uri: "/_matrix/key/v2/server",
      headers: [],
      body: :none,
      origin: me,
      destination: server
    }

    with {:ok, %{status: 200, body: doc}} <- Transport.deliver(request),
         {:ok, doc} <- check(doc, server, now()) do
      {:ok, doc}
    else
      {:ok, %{status: status}} -> {:error, {:status, status}}
      {:error, _} = error -> error
    end
  end

  @doc "Is `doc` a key document of `server`, signed by its own keys? Pure, but for `now`."
  @spec check(term(), String.t(), integer()) :: {:ok, map()} | {:error, term()}
  def check(
        %{"server_name" => server, "verify_keys" => keys, "valid_until_ts" => until} = doc,
        server,
        now
      )
      when is_map(keys) and is_integer(until) do
    if self_signed?(doc, server, keys),
      do: {:ok, %{doc | "valid_until_ts" => min(until, now + @max_valid_ms)}},
      else: {:error, :bad_signature}
  end

  def check(_doc, _server, _now), do: {:error, :bad_key_document}

  defp self_signed?(doc, server, keys) do
    Enum.any?(keys, fn
      {"ed25519:" <> version = key_id, %{"key" => key}} when is_binary(key) ->
        has_sig? = is_binary(get_in(doc, ["signatures", server, key_id]))
        has_sig? and signed?(doc, server, key, version)

      _ ->
        false
    end)
  end

  defp signed?(doc, server, key, version) do
    JSON.signed?(doc, server, Ed25519.VerifyKey.from_base64(key, version))
  rescue
    _ -> false
  end

  defp now, do: System.system_time(:millisecond)
end
