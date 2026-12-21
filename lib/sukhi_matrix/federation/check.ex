# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Federation.Check do
  @moduledoc """
  What an event from another server must be before the room's rules are
  asked about it: well formed, not too large, named by its reference hash,
  signed by its sender's server (and, for a restricted join, by the server
  that let it in), and its content as hashed. An event whose content hash
  does not match is kept redacted (spec, "Checks performed on receipt of a
  PDU"); a bad signature is refused.

  What comes out has an `event_id` and no `unsigned`.

  https://spec.matrix.org/v1.16/server-server-api/#checks-performed-on-receipt-of-a-pdu
  """

  alias Polyjuice.Util.{Ed25519, JSON, RoomVersion}
  alias SukhiMatrix.Federation.{RemoteKeys, Self}
  alias SukhiMatrix.{Limits, Pdu, ServerKeys}

  @doc "Check `pdu` as it came on the wire, for a room of `version`. `me` is who asks for keys."
  @spec event(String.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def event(me, version, pdu) when is_map(pdu) do
    pdu = Map.drop(pdu, ["unsigned", "event_id"])

    with :ok <- shape(pdu),
         :ok <- size(pdu),
         {:ok, id} <- Pdu.event_id(version, pdu) |> or_error(:no_event_id),
         pdu = Map.put(pdu, "event_id", id),
         {:ok, redacted} <-
           RoomVersion.redact(version, Map.delete(pdu, "event_id")) |> or_error(:unredactable),
         :ok <- signatures(me, version, redacted, pdu),
         {:ok, pdu} <- hash(version, pdu) do
      {:ok, pdu}
    end
  end

  def event(_me, _version, _pdu), do: {:error, :malformed}

  defp or_error(:error, reason), do: {:error, reason}
  defp or_error(ok, _), do: ok

  defp shape(pdu) do
    ok? =
      is_binary(pdu["type"]) and is_binary(pdu["sender"]) and is_map(pdu["content"]) and
        is_integer(pdu["origin_server_ts"]) and is_integer(pdu["depth"]) and
        strings?(pdu["prev_events"]) and strings?(pdu["auth_events"]) and
        is_map(pdu["hashes"]) and is_map(pdu["signatures"]) and
        (is_binary(pdu["room_id"]) or pdu["type"] == "m.room.create") and
        (is_nil(pdu["state_key"]) or is_binary(pdu["state_key"])) and
        Self.domain(pdu["sender"]) != nil and String.starts_with?(pdu["sender"], "@")

    if ok?, do: :ok, else: {:error, :malformed}
  end

  defp strings?(list), do: is_list(list) and Enum.all?(list, &is_binary/1)

  defp size(pdu) do
    {:ok, json} = JSON.canonical_json(pdu)

    if byte_size(json) <= Limits.get(:event_bytes) and
         byte_size(pdu["type"]) <= Limits.get(:field_bytes) and
         byte_size(pdu["state_key"] || "") <= Limits.get(:field_bytes),
       do: :ok,
       else: {:error, :too_large}
  end

  # the sender's server always signs; so does the one that authorised a restricted join
  defp signatures(me, version, redacted, pdu) do
    servers =
      [Self.domain(pdu["sender"])] ++
        case pdu do
          %{"type" => "m.room.member", "content" => %{"join_authorised_via_users_server" => user}}
          when is_binary(user) ->
            List.wrap(Self.domain(user))

          _ ->
            []
        end

    if Enum.all?(servers, &signed_by?(me, version, redacted, &1, pdu["origin_server_ts"])),
      do: :ok,
      else: {:error, :bad_signature}
  end

  @doc "Is `object` (already redacted, for an event) signed by one of `server`'s keys good at `ts`?"
  @spec signed_by?(String.t(), String.t(), map(), String.t(), integer()) :: boolean()
  def signed_by?(me, version, object, server, ts) do
    strict = version not in ~w(1 2 3 4)

    case object["signatures"] do
      %{^server => %{} = sigs} ->
        Enum.any?(sigs, fn {key_id, _} ->
          with "ed25519:" <> v <- key_id,
               {:ok, public} <- key(me, server, key_id, ts, strict) do
            JSON.signed?(object, server, Ed25519.VerifyKey.from_base64(public, v))
          else
            _ -> false
          end
        end)

      _ ->
        false
    end
  rescue
    _ -> false
  end

  # our own events come back in other servers' answers: checked against our keys
  defp key(me, server, key_id, ts, strict) do
    if Self.hosts?(server) do
      doc = ServerKeys.document()

      case doc do
        %{"verify_keys" => %{^key_id => %{"key" => key}}} -> {:ok, key}
        %{"old_verify_keys" => %{^key_id => %{"key" => key}}} -> {:ok, key}
        _ -> {:error, :unknown_key}
      end
    else
      RemoteKeys.get(me, server, key_id, ts, strict)
    end
  end

  @doc """
  Is each of `events` (checked already, `by_id` has them all) allowed by the
  state its own `auth_events` make, the room's create event added (from room
  version 12 no event names it)?
  """
  @spec authorised([map()], %{String.t() => map()}, map()) :: :ok | {:error, :auth_failed}
  def authorised(events, by_id, create) do
    Enum.reduce_while(events, :ok, fn ev, :ok ->
      auth = for id <- ev["auth_events"], found = by_id[id], do: found
      state = SukhiMatrix.Rules.state_of(auth) |> Map.put_new({"m.room.create", ""}, create)

      cond do
        ev["type"] == "m.room.create" -> {:cont, :ok}
        SukhiMatrix.Rules.check(ev, state) == :allowed -> {:cont, :ok}
        true -> {:halt, {:error, :auth_failed}}
      end
    end)
  end

  defp hash(version, pdu) do
    bare = Map.drop(pdu, ["event_id", "hashes", "signatures", "unsigned"])

    with {:ok, hash} <- RoomVersion.compute_content_hash(version, bare) |> or_error(:unhashable) do
      case pdu["hashes"]["sha256"] == Base.encode64(hash, padding: false) do
        true ->
          {:ok, pdu}

        false ->
          {:ok, kept} = RoomVersion.redact(version, Map.delete(pdu, "event_id"))
          {:ok, Map.put(kept, "event_id", pdu["event_id"])}
      end
    end
  end
end
