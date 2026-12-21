# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Federation.Keys do
  @moduledoc """
  End-to-end encryption keys between servers.

  Asked of us (`query/2`, `claim/2`): the keys of our users, to another
  server's users. Asking (`remote_query/2`, `remote_claim/2`): the keys of
  other servers' users, for our users. Nothing of theirs is kept between
  asks: every `/keys/query` of a remote user goes to their server.

  Told to us (`device_list_update/2`, `signing_key_update/2`, from
  `SukhiMatrix.Federation.Edu`): a remote user's device or cross-signing keys
  changed. Those are kept with the rest of the keys, so that `/sync` tells of
  the change as for a local user, to those who share a room with them.
  Telling (`announce_device/2` and the others): the same to the servers of
  those who share a room with our user.
  """

  alias SukhiMatrix.Federation.{Client, Outbox, Self}
  alias SukhiMatrix.Store
  alias SukhiMatrix.Store.Keys, as: KeyStore

  @type reply :: {pos_integer(), map()}

  @ask_ms 10_000

  # ── asked of us ─────────────────────────────────────────────────────────

  @doc "`POST /user/keys/query`: the keys of our users (device keys, master and self-signing keys)."
  @spec query(map(), map()) :: reply()
  def query(%{destination: me}, %{"device_keys" => %{} = wanted}) do
    if Enum.all?(wanted, fn {u, d} ->
         is_binary(u) and is_list(d) and Enum.all?(d, &is_binary/1)
       end) do
      users = for {u, _} <- wanted, Self.domain(u) == me, do: u
      devices = Enum.group_by(KeyStore.device_keys(users), & &1.user_id)

      shown =
        Map.new(users, fn user ->
          only = wanted[user]

          {user,
           for(
             row <- Map.get(devices, user, []),
             only == [] or row.device_id in only,
             into: %{},
             do: {row.device_id, row.keys}
           )}
        end)

      cross = KeyStore.cross_signing_keys(users)

      {200,
       %{
         "device_keys" => shown,
         "master_keys" => usage(cross, "master"),
         "self_signing_keys" => usage(cross, "self_signing")
       }}
    else
      error(400, "M_BAD_JSON", "device_keys must map user IDs to lists of device IDs")
    end
  end

  def query(_caller, _body), do: error(400, "M_BAD_JSON", "device_keys must be an object")

  defp usage(rows, usage),
    do: for(%{usage: ^usage} = row <- rows, into: %{}, do: {row.user_id, row.key})

  @doc "`POST /user/keys/claim`: one one-time key for each device asked, of our users."
  @spec claim(map(), map()) :: reply()
  def claim(%{destination: me}, %{"one_time_keys" => %{} = wanted}) do
    if Enum.all?(wanted, fn {u, d} -> is_binary(u) and algorithms?(d) end) do
      claimed =
        for {user, devices} <- wanted, Self.domain(user) == me, into: %{} do
          keys =
            for {device_id, algorithm} <- devices,
                {key_id, key} <- [KeyStore.claim(user, device_id, algorithm)],
                into: %{},
                do: {device_id, %{key_id => key}}

          {user, keys}
        end

      SukhiMatrix.Wake.ring(for {u, d} <- claimed, d != %{}, do: u)
      {200, %{"one_time_keys" => claimed}}
    else
      error(400, "M_BAD_JSON", "one_time_keys must map user IDs to devices and algorithms")
    end
  end

  def claim(_caller, _body), do: error(400, "M_BAD_JSON", "one_time_keys must be an object")

  defp algorithms?(%{} = d), do: Enum.all?(d, fn {k, v} -> is_binary(k) and is_binary(v) end)
  defp algorithms?(_), do: false

  # ── asking ──────────────────────────────────────────────────────────────

  @doc """
  Ask each server for its users' keys. `wanted`: user → device IDs. Gives
  what came back (as `/keys/query` answers) and `failures` by server.
  """
  @spec remote_query(String.t(), map()) :: map()
  def remote_query(me, wanted) do
    ask(me, wanted, "/_matrix/federation/v1/user/keys/query", &%{"device_keys" => &1})
    |> Enum.reduce(
      %{
        "device_keys" => %{},
        "master_keys" => %{},
        "self_signing_keys" => %{},
        "failures" => %{}
      },
      fn
        {server, {:ok, asked, body}}, acc ->
          acc
          |> merge("device_keys", body["device_keys"], server, &devices(&1, &2, asked))
          |> merge("master_keys", body["master_keys"], server, &cross(&1, &2, "master"))
          |> merge(
            "self_signing_keys",
            body["self_signing_keys"],
            server,
            &cross(&1, &2, "self_signing")
          )

        {server, {:error, failure}}, acc ->
          put_in(acc, ["failures", server], failure)
      end
    )
  end

  @doc "Claim one-time keys: `wanted` is user → device → algorithm."
  @spec remote_claim(String.t(), map()) :: map()
  def remote_claim(me, wanted) do
    ask(me, wanted, "/_matrix/federation/v1/user/keys/claim", &%{"one_time_keys" => &1})
    |> Enum.reduce(%{"one_time_keys" => %{}, "failures" => %{}}, fn
      {server, {:ok, asked, body}}, acc ->
        got =
          case body["one_time_keys"] do
            %{} = users ->
              for {user, %{} = devices} <- users,
                  Self.domain(user) == server,
                  asked[user] != nil,
                  into: %{},
                  do:
                    {user,
                     for(
                       {device, %{} = keys} <- devices,
                       Map.has_key?(asked[user], device),
                       into: %{},
                       do: {device, keys}
                     )}

            _ ->
              %{}
          end

        Map.update!(acc, "one_time_keys", &Map.merge(&1, got))

      {server, {:error, failure}}, acc ->
        put_in(acc, ["failures", server], failure)
    end)
  end

  # one request to each server, together
  defp ask(me, wanted, path, wrap) do
    by_server = Enum.group_by(wanted, fn {user, _} -> Self.domain(user) end)

    by_server
    |> Task.async_stream(
      fn {server, users} ->
        asked = Map.new(users)

        case Client.post(me, server, path, wrap.(asked)) do
          {:ok, %{} = body} -> {server, {:ok, asked, body}}
          {:ok, _} -> {server, {:error, failure("M_UNKNOWN", "Not an answer")}}
          {:error, {:status, s, _}} -> {server, {:error, failure("M_UNKNOWN", "Answered #{s}")}}
          {:error, _} -> {server, {:error, failure("M_UNKNOWN", "Could not be reached")}}
        end
      end,
      timeout: @ask_ms,
      on_timeout: :kill_task,
      zip_input_on_exit: true,
      max_concurrency: 10
    )
    |> Enum.map(fn
      {:ok, {server, result}} -> {server, result}
      {:exit, {{server, _}, _}} -> {server, {:error, failure("M_UNKNOWN", "No answer in time")}}
    end)
  end

  defp failure(code, text), do: %{"errcode" => code, "error" => text}

  defp merge(acc, key, %{} = given, server, keep) do
    Map.update!(acc, key, &Map.merge(&1, keep.(given, server)))
  end

  defp merge(acc, _key, _given, _server, _keep), do: acc

  # a server speaks for its own users only, and for the devices it has named
  defp devices(given, server, asked) do
    for {user, %{} = by_device} <- given,
        Self.domain(user) == server,
        asked[user] != nil,
        into: %{} do
      kept =
        for {device, %{} = keys} <- by_device,
            keys["user_id"] == user and keys["device_id"] == device,
            asked[user] == [] or device in asked[user],
            into: %{},
            do: {device, keys}

      {user, kept}
    end
  end

  defp cross(given, server, usage) do
    for {user, %{} = key} <- given,
        key["user_id"] == user and key["usage"] == [usage],
        Self.domain(user) == server,
        into: %{},
        do: {user, key}
  end

  # ── told to us ──────────────────────────────────────────────────────────

  @doc "`m.device_list_update` from `origin`: keep the device's keys, or forget it."
  @spec device_list_update(String.t(), map()) :: :ok
  def device_list_update(origin, %{"user_id" => user, "device_id" => device} = content)
      when is_binary(user) and is_binary(device) do
    if Self.domain(user) == origin and Store.joined_rooms(user) != [] do
      case content do
        %{"deleted" => true} ->
          KeyStore.forget_device(user, device)
          ring(user)

        %{"keys" => %{"user_id" => ^user, "device_id" => ^device} = keys} ->
          if KeyStore.device_keys(user, device) |> keys_of() != keys do
            KeyStore.put_device_keys(user, device, keys)
            ring(user)
          end

        _ ->
          :ok
      end
    end

    :ok
  end

  def device_list_update(_origin, _content), do: :ok

  defp keys_of(nil), do: nil
  defp keys_of(row), do: row.keys

  @doc "`m.signing_key_update` from `origin`: the user's master and self-signing keys."
  @spec signing_key_update(String.t(), map()) :: :ok
  def signing_key_update(origin, %{"user_id" => user} = content) when is_binary(user) do
    if Self.domain(user) == origin and Store.joined_rooms(user) != [] do
      kept = KeyStore.cross_signing_keys_of(user)

      changed =
        for {field, usage} <- [{"master_key", "master"}, {"self_signing_key", "self_signing"}],
            %{"user_id" => ^user, "usage" => [^usage]} = key <- [content[field]],
            kept[usage] == nil or kept[usage].key != key do
          :ok = KeyStore.put_cross_signing_key(user, usage, key)
        end

      if changed != [], do: ring(user)
    end

    :ok
  end

  def signing_key_update(_origin, _content), do: :ok

  defp ring(user), do: SukhiMatrix.Wake.ring(sharing(user))

  # ── telling ─────────────────────────────────────────────────────────────

  @doc "Our user's device has new keys: tell the servers of those who share a room."
  @spec announce_device(String.t(), String.t()) :: :ok
  def announce_device(user_id, device_id) do
    case KeyStore.device_keys(user_id, device_id) do
      nil -> :ok
      row -> update(user_id, %{"device_id" => device_id, "keys" => row.keys})
    end
  end

  @doc "Our user's device was signed out."
  @spec announce_gone(String.t(), String.t()) :: :ok
  def announce_gone(user_id, device_id),
    do: update(user_id, %{"device_id" => device_id, "deleted" => true})

  defp update(user_id, extra) do
    # No chain of stream IDs is kept: `prev_id` is empty, so a server that
    # has missed one learns of it by asking (`/user/keys/query`).
    content =
      Map.merge(extra, %{
        "user_id" => user_id,
        "stream_id" => System.system_time(:millisecond),
        "prev_id" => []
      })

    Outbox.edu(Self.default(), servers(user_id), "m.device_list_update", content)
  end

  @doc "Our user's cross-signing keys changed."
  @spec announce_cross_signing(String.t()) :: :ok
  def announce_cross_signing(user_id) do
    kept = KeyStore.cross_signing_keys_of(user_id)

    content =
      for {field, usage} <- [{"master_key", "master"}, {"self_signing_key", "self_signing"}],
          kept[usage] != nil,
          into: %{"user_id" => user_id},
          do: {field, kept[usage].key}

    if Map.has_key?(content, "master_key"),
      do: Outbox.edu(Self.default(), servers(user_id), "m.signing_key_update", content),
      else: :ok
  end

  @doc "Everyone who shares a room with the user (and the user)."
  @spec sharing(String.t()) :: [String.t()]
  def sharing(user_id) do
    rooms = Store.joined_rooms(user_id)
    Enum.uniq([user_id | for({_, u} <- KeyStore.joined_members(rooms), do: u)])
  end

  defp servers(user_id) do
    for u <- sharing(user_id), d = Self.domain(u), not Self.hosts?(d), uniq: true, do: d
  end

  defp error(status, code, text), do: {status, %{"errcode" => code, "error" => text}}
end
