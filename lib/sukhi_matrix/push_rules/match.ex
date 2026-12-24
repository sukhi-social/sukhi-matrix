# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.PushRules.Match do
  @moduledoc """
  What a user's push rules say of an event (Client-Server API, "Push Rules"):
  nothing, notify, or notify and highlight. Pure: the ruleset
  (`SukhiMatrix.PushRules.ruleset/2`), the event, and what the rules may ask
  about the room come in.

  The rules are asked kind by kind, in their order, and the first enabled one
  that matches decides. A condition this server does not know matches nothing.

  The three old rules that look for a name in the text (`contains_display_name`,
  `contains_user_name`, `roomnotif`) are left out for an event that says itself
  whom it mentions (`m.mentions`), as the spec has it.

  An encrypted event shows only its type and what it relates to, so the rules
  for encrypted events decide; the client, which can read it, corrects the
  count.
  """

  alias SukhiMatrix.PushRules

  @typedoc """
  What the rules may ask about the room: how many are joined, the user's
  display name in it, and whether the event's sender may notify everyone
  (`sender_notification_permission`, by its `key`).
  """
  @type room :: %{
          member_count: non_neg_integer(),
          display_name: String.t() | nil,
          may_notify?: (String.t() -> boolean())
        }

  @by_name ~w(.m.rule.contains_display_name .m.rule.contains_user_name .m.rule.roomnotif)

  # longer than any word one waits for; a rule with a longer pattern matches nothing
  @max_pattern 512

  @doc "What `ruleset` says of `event`."
  @spec outcome(map(), map(), room()) :: :none | :notify | :highlight
  def outcome(ruleset, event, room) do
    says_whom? = is_map(event["content"]) and Map.has_key?(event["content"], "m.mentions")

    rule =
      Enum.find_value(PushRules.kinds(), fn kind ->
        Enum.find(ruleset[kind] || [], fn rule ->
          rule["enabled"] != false and not (says_whom? and rule["rule_id"] in @by_name) and
            matches?(kind, rule, event, room)
        end)
      end)

    does((rule && rule["actions"]) || [])
  end

  defp does(actions) do
    cond do
      "notify" not in actions -> :none
      Enum.any?(actions, &highlight?/1) -> :highlight
      true -> :notify
    end
  end

  # a highlight tweak with no value is true
  defp highlight?(%{"set_tweak" => "highlight"} = tweak),
    do: Map.get(tweak, "value", true) != false

  defp highlight?(_), do: false

  defp matches?(kind, rule, event, room) when kind in ["override", "underride"],
    do: Enum.all?(rule["conditions"] || [], &holds?(&1, event, room))

  defp matches?("content", rule, event, _room),
    do: event_match?(event, "content.body", rule["pattern"])

  defp matches?("room", rule, event, _room), do: event["room_id"] == rule["rule_id"]
  defp matches?("sender", rule, event, _room), do: event["sender"] == rule["rule_id"]

  # ── conditions ──────────────────────────────────────────────────────────

  defp holds?(%{"kind" => "event_match", "key" => key, "pattern" => pattern}, event, _room),
    do: event_match?(event, key, pattern)

  defp holds?(%{"kind" => "event_property_is", "key" => key, "value" => value}, event, _room),
    do: scalar?(value) and at(event, key) === {:ok, value}

  defp holds?(
         %{"kind" => "event_property_contains", "key" => key, "value" => value},
         event,
         _room
       ) do
    case at(event, key) do
      {:ok, list} when is_list(list) -> scalar?(value) and Enum.any?(list, &(&1 === value))
      _ -> false
    end
  end

  defp holds?(%{"kind" => "contains_display_name"}, event, %{display_name: name})
       when is_binary(name) and name != "" do
    case at(event, "content.body") do
      {:ok, body} when is_binary(body) -> found?(body, [Regex.escape(name)], :word)
      _ -> false
    end
  end

  defp holds?(%{"kind" => "room_member_count", "is" => is}, _event, room) when is_binary(is) do
    case Regex.run(~r/\A(==|<=|>=|<|>|)([0-9]+)\z/, is) do
      [_, op, n] -> compare(op, room.member_count, String.to_integer(n))
      nil -> false
    end
  end

  defp holds?(%{"kind" => "sender_notification_permission", "key" => key}, _event, room)
       when is_binary(key),
       do: room.may_notify?.(key)

  defp holds?(_unknown, _event, _room), do: false

  defp compare("<", a, b), do: a < b
  defp compare(">", a, b), do: a > b
  defp compare("<=", a, b), do: a <= b
  defp compare(">=", a, b), do: a >= b
  defp compare(_equal, a, b), do: a == b

  defp scalar?(v), do: is_binary(v) or is_integer(v) or is_boolean(v) or is_nil(v)

  # The property a dotted key names; a dot inside a name is written `\.`,
  # and a backslash `\\`.
  defp at(event, key) when is_binary(key) do
    Enum.reduce_while(path(key, "", []), {:ok, event}, fn name, {:ok, value} ->
      case value do
        %{^name => inner} -> {:cont, {:ok, inner}}
        _ -> {:halt, :error}
      end
    end)
  end

  defp at(_event, _key), do: :error

  defp path("", name, names), do: Enum.reverse([name | names])

  defp path(<<?\\, c, rest::binary>>, name, names) when c in [?., ?\\],
    do: path(rest, <<name::binary, c>>, names)

  defp path(<<?., rest::binary>>, name, names), do: path(rest, "", [name | names])
  defp path(<<c, rest::binary>>, name, names), do: path(rest, <<name::binary, c>>, names)

  # ── patterns ────────────────────────────────────────────────────────────

  # `*` is any text, `?` any one character, in any case. The whole value has
  # to match, but for `content.body`, where whole words of it are enough.
  defp event_match?(event, key, pattern) when is_binary(pattern) do
    case at(event, key) do
      {:ok, value} when is_binary(value) ->
        String.length(pattern) <= @max_pattern and
          found?(value, pieces(pattern), if(key == "content.body", do: :word, else: :whole))

      _ ->
        false
    end
  end

  defp event_match?(_event, _key, _pattern), do: false

  # What stands between the stars, each a regex that can match in one way only.
  defp pieces(pattern) do
    for piece <- String.split(pattern, "*") do
      piece |> String.split("?") |> Enum.map_join(".", &Regex.escape/1)
    end
  end

  # The pieces are looked for one after the other, each at its first place
  # after the one before: that finds a match if there is one, and never goes
  # back, however many stars a pattern has.
  defp found?(value, pieces, how) do
    {start, stop} =
      case how do
        :whole -> {"\\A", "\\z"}
        :word -> {"(?<![A-Za-z0-9_])", "(?![A-Za-z0-9_])"}
      end

    last = length(pieces) - 1

    pieces
    |> Enum.with_index()
    |> Enum.reduce_while(0, fn {piece, i}, from ->
      source = if(i == 0, do: start, else: "") <> piece <> if(i == last, do: stop, else: "")

      case :re.run(value, source, [
             :unicode,
             :caseless,
             :dotall,
             {:offset, from},
             {:capture, :first, :index}
           ]) do
        {:match, [{at, length}]} -> {:cont, at + length}
        _ -> {:halt, nil}
      end
    end)
    |> is_integer()
  end
end
