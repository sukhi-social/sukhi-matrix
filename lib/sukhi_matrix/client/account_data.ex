# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Client.AccountData do
  @moduledoc """
  What a user's clients keep on the server for themselves: account data,
  for the account and per room, and push rules (`SukhiMatrix.PushRules`),
  which are kept as account data of type `m.push_rules`. Each function
  answers `{status, body}`, as `SukhiMatrix.Client`'s do.

  Account data is the user's own: it is read and written only by the user
  it belongs to, which is checked here, once, for every endpoint. A write
  rings the user's waiting `/sync`s (`SukhiMatrix.Wake`), so their
  other devices learn of it.

  `m.push_rules` and `m.fully_read` are the server's to write (the spec:
  through the push rule and read marker endpoints), so a client cannot put
  them here.
  """

  alias SukhiMatrix.{Limits, PushRules, Store, Wake}
  alias SukhiMatrix.Auth

  @type reply :: {pos_integer(), map()}

  @push_rules "m.push_rules"
  @servers ["m.push_rules", "m.fully_read"]

  # ── account data ────────────────────────────────────────────────────────

  @doc "`GET /user/{userId}/account_data/{type}`, and the room's with a room ID."
  @spec get(Auth.t(), String.t(), String.t(), String.t()) :: reply()
  def get(%Auth{} = who, user_id, room_id \\ "", type) do
    with :ok <- own(who, user_id),
         :ok <- room_id(room_id) do
      case {room_id, type} do
        {"", @push_rules} ->
          {200, push_rules(who)}

        _ ->
          case Store.account_data(user_id, room_id, type) do
            nil -> error(404, "M_NOT_FOUND", "No account data of that type")
            row -> {200, row.content}
          end
      end
    end
  end

  @doc "`PUT /user/{userId}/account_data/{type}`, and the room's with a room ID."
  @spec put(Auth.t(), String.t(), String.t(), String.t(), map()) :: reply()
  def put(%Auth{} = who, user_id, room_id \\ "", type, content) do
    with :ok <- own(who, user_id),
         :ok <- room_id(room_id),
         :ok <- writable(type) do
      keep(who, room_id, type, content)
    end
  end

  @doc """
  The account data `/sync` gives: the account's and each room's whose
  place in the stream is past `since` (all of it, `since` nil) and no later
  than `upto`, as events. On a first sync the push rules come too, kept or
  not, since a client reads its rules from there.
  """
  @spec for_sync(Auth.t(), String.t() | nil, String.t()) :: {[map()], %{String.t() => [map()]}}
  def for_sync(%Auth{} = who, since, upto) do
    rows =
      for row <- Store.account_data(who.user_id),
          (since == nil or row.stream > since) and row.stream <= upto,
          do: row

    {global, rooms} = Enum.split_with(rows, &(&1.room_id == ""))

    global = Enum.map(global, &event(who, &1))

    global =
      if since == nil and not Enum.any?(global, &(&1["type"] == @push_rules)),
        do: [%{"type" => @push_rules, "content" => push_rules(who)} | global],
        else: global

    by_room =
      rooms
      |> Enum.group_by(& &1.room_id)
      |> Map.new(fn {room_id, rows} -> {room_id, Enum.map(rows, &event(who, &1))} end)

    {global, by_room}
  end

  defp event(who, %{data_type: @push_rules, room_id: ""}),
    do: %{"type" => @push_rules, "content" => push_rules(who)}

  defp event(_who, row), do: %{"type" => row.data_type, "content" => row.content}

  # ── push rules ──────────────────────────────────────────────────────────

  @doc "`GET /pushrules/`, and `GET /pushrules/global/` (`scope` given)."
  @spec push_rules(Auth.t(), String.t() | nil) :: reply()
  def push_rules(%Auth{} = who, nil), do: {200, push_rules(who)}

  def push_rules(%Auth{} = who, scope) do
    with :ok <- scope(scope), do: {200, push_rules(who)["global"]}
  end

  defp push_rules(who), do: %{"global" => PushRules.ruleset(who.user_id, kept(who))}

  @doc "`GET /pushrules/global/{kind}/{ruleId}`, or one of its fields (`enabled`, `actions`)."
  @spec get_rule(Auth.t(), String.t(), String.t(), String.t(), String.t() | nil) :: reply()
  def get_rule(%Auth{} = who, scope, kind, rule_id, field \\ nil) do
    with :ok <- scope(scope) do
      case PushRules.rule(who.user_id, kept(who), kind, rule_id) do
        nil -> error(404, "M_NOT_FOUND", "No such push rule")
        rule when field == nil -> {200, rule}
        rule -> {200, %{field => rule[field]}}
      end
    end
  end

  @doc "`PUT /pushrules/global/{kind}/{ruleId}`, placed by `before` or `after` in the query."
  @spec put_rule(Auth.t(), String.t(), String.t(), String.t(), map(), map()) :: reply()
  def put_rule(%Auth{} = who, scope, kind, rule_id, body, query) do
    with :ok <- scope(scope),
         do: change_rules(who, &PushRules.put(&1, kind, rule_id, body, query))
  end

  @doc "`DELETE /pushrules/global/{kind}/{ruleId}`."
  @spec delete_rule(Auth.t(), String.t(), String.t(), String.t()) :: reply()
  def delete_rule(%Auth{} = who, scope, kind, rule_id) do
    with :ok <- scope(scope), do: change_rules(who, &PushRules.delete(&1, kind, rule_id))
  end

  @doc "`PUT /pushrules/global/{kind}/{ruleId}/enabled` and `/actions`."
  @spec set_rule(Auth.t(), String.t(), String.t(), String.t(), String.t(), map()) :: reply()
  def set_rule(%Auth{} = who, scope, kind, rule_id, field, body) do
    with :ok <- scope(scope) do
      change_rules(who, &PushRules.set(who.user_id, &1, kind, rule_id, field, body[field]))
    end
  end

  defp change_rules(who, change) do
    case change.(kept(who)) do
      {:ok, kept} -> keep(who, "", @push_rules, kept)
      {:error, status, errcode, message} -> error(status, errcode, message)
    end
  end

  defp kept(who) do
    case Store.account_data(who.user_id, "", @push_rules) do
      nil -> nil
      row -> row.content
    end
  end

  # ── shared ──────────────────────────────────────────────────────────────

  defp keep(who, room_id, type, content) do
    with :ok <- size(type, content),
         :ok <- quota(who, room_id, type) do
      :ok = Store.put_account_data(who.user_id, room_id, type, content)
      Wake.ring([who.user_id])
      {200, %{}}
    end
  end

  # The push rules are one record that grows rule by rule.
  defp size(@push_rules, content) do
    if Limits.fits?(content, :push_rules_bytes),
      do: :ok,
      else: error(413, "M_TOO_LARGE", "Your push rules are too large")
  end

  defp size(_type, _content), do: :ok

  # What is kept already may always be changed.
  defp quota(who, room_id, type) do
    if Store.account_data(who.user_id, room_id, type) != nil or
         Store.account_data_count(who.user_id) < Limits.get(:account_data_per_user),
       do: :ok,
       else: error(400, "M_RESOURCE_LIMIT_EXCEEDED", "Too much account data")
  end

  defp own(%Auth{user_id: user_id}, user_id), do: :ok
  defp own(_who, _user_id), do: error(403, "M_FORBIDDEN", "Not your account data")

  defp room_id(""), do: :ok
  defp room_id("!" <> _), do: :ok
  defp room_id(_), do: error(400, "M_INVALID_PARAM", "Not a room ID")

  defp writable(type) when type in @servers,
    do: error(405, "M_BAD_JSON", "#{type} is written through its own endpoint")

  defp writable(""), do: error(400, "M_INVALID_PARAM", "Account data needs a type")
  defp writable(_type), do: :ok

  defp scope("global"), do: :ok
  defp scope(_), do: error(400, "M_INVALID_PARAM", "The only scope is global")

  defp error(status, errcode, message), do: {status, %{"errcode" => errcode, "error" => message}}
end
