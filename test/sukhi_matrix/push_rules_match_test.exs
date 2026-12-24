# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.PushRulesMatchTest do
  # What push rules say of an event: pure, no store.
  use ExUnit.Case, async: true

  alias SukhiMatrix.PushRules
  alias SukhiMatrix.PushRules.Match

  @alice "@alice:sukhi.social"
  @room %{member_count: 5, display_name: "Alice L.", may_notify?: &__MODULE__.nobody/1}

  def nobody(_key), do: false

  defp event(fields),
    do: Map.merge(%{"type" => "m.room.message", "sender" => "@bob:x", "room_id" => "!r"}, fields)

  defp text(body, more \\ %{}),
    do: event(%{"content" => Map.merge(%{"msgtype" => "m.text", "body" => body}, more)})

  defp outcome(event, opts \\ []) do
    @alice
    |> PushRules.ruleset(opts[:kept])
    |> Match.outcome(event, Map.merge(@room, Map.new(opts[:room] || [])))
  end

  # one override rule of the user's, that highlights
  defp override(conditions) do
    actions = ["notify", %{"set_tweak" => "highlight"}]
    body = %{"actions" => actions, "conditions" => conditions}
    {:ok, kept} = PushRules.put(nil, "override", "mine", body, %{})
    kept
  end

  defp holds?(event, condition, room \\ []),
    do: outcome(event, kept: override([condition]), room: room) == :highlight

  defp match(key, pattern),
    do: %{"kind" => "event_match", "key" => key, "pattern" => pattern}

  test "the defaults: a message notifies; a notice, an edit, a reaction and a member event do not" do
    assert outcome(text("hello")) == :notify
    assert outcome(event(%{"type" => "m.room.encrypted", "content" => %{}})) == :notify
    assert outcome(text("beep", %{"msgtype" => "m.notice"})) == :none
    assert outcome(event(%{"type" => "m.reaction", "content" => %{}})) == :none
    assert outcome(event(%{"type" => "org.example.other", "content" => %{}})) == :none

    edit = %{"m.relates_to" => %{"rel_type" => "m.replace", "event_id" => "$e"}}
    assert outcome(text("* alice", edit)) == :none

    join = %{"type" => "m.room.member", "state_key" => "@bob:x"}
    assert outcome(event(Map.put(join, "content", %{"membership" => "join"}))) == :none
  end

  test "a mention highlights: by m.mentions, or by name where the event does not say whom" do
    assert outcome(text("hey", %{"m.mentions" => %{"user_ids" => [@alice]}})) == :highlight
    assert outcome(text("hey ALICE!")) == :highlight
    assert outcome(text("thanks, alice l.")) == :highlight
    assert outcome(text("malice")) == :notify

    # it says that it mentions no one
    assert outcome(text("hey alice", %{"m.mentions" => %{}})) == :notify
    assert outcome(text("hey", %{"m.mentions" => %{"user_ids" => ["@bob:x"]}})) == :notify
  end

  test "the whole room is mentioned only by who may" do
    everyone = text("@room hi", %{"m.mentions" => %{"room" => true}})
    assert outcome(everyone) == :notify
    assert outcome(everyone, room: [may_notify?: &(&1 == "room")]) == :highlight
    assert outcome(text("@room hi"), room: [may_notify?: &(&1 == "room")]) == :highlight
  end

  test "the first rule that matches decides, and one that is off does not" do
    {:ok, muted} = PushRules.put(nil, "room", "!r", %{"actions" => []}, %{})
    assert outcome(text("hello"), kept: muted) == :none
    # the kinds above a room rule still speak
    assert outcome(text("alice"), kept: muted) == :highlight

    {:ok, off} = PushRules.set(@alice, muted, "room", "!r", "enabled", false)
    assert outcome(text("hello"), kept: off) == :notify

    {:ok, bob} = PushRules.put(nil, "sender", "@bob:x", %{"actions" => []}, %{})
    assert outcome(text("hello"), kept: bob) == :none

    {:ok, master} = PushRules.set(@alice, nil, "override", ".m.rule.master", "enabled", true)
    assert outcome(text("alice"), kept: master) == :none
  end

  test "a word of the body, and the whole of anything else, with * and ?, in any case" do
    assert holds?(text("a piece of Cake, please"), match("content.body", "cake"))
    assert holds?(text("cakes"), match("content.body", "cak*"))
    assert holds?(text("a cork cap"), match("content.body", "c?rk*c?p"))
    refute holds?(text("cakes"), match("content.body", "cake"))
    refute holds?(text("pancake"), match("content.body", "cake"))
    # a letter that is not A to Z ends a word
    assert holds?(text("このケーキです"), match("content.body", "ケーキ"))
    # nothing in a pattern is a regex
    refute holds?(text("abc"), match("content.body", "a.c"))
    assert holds?(text("a.c"), match("content.body", "a.c"))

    assert holds?(text("x"), match("type", "M.ROOM.*"))
    refute holds?(text("x"), match("type", "room"))
    assert holds?(text("x"), match("type", "m.*.mess*e"))
    refute holds?(text("x"), match("type", "m.room.message*e"))
    # not there, or not text
    refute holds?(text("x"), match("content.nothing", "*"))
    refute holds?(event(%{"content" => %{"n" => 5}}), match("content.n", "*"))
  end

  test "a pattern of many stars takes no longer than its text" do
    body = String.duplicate("a ", 20_000)
    pattern = String.duplicate("a*", 200) <> "b"
    {time, false} = :timer.tc(fn -> holds?(text(body), match("content.body", pattern)) end)
    assert time < 2_000_000
  end

  test "properties: exact, and the dots in a name" do
    is = &%{"kind" => "event_property_is", "key" => &1, "value" => &2}
    contains = &%{"kind" => "event_property_contains", "key" => &1, "value" => &2}

    content = %{"a.b" => %{"c" => 1}, "yes" => true, "list" => ["x", 2], "no" => nil}
    event = event(%{"content" => content})

    assert holds?(event, is.("content.a\\.b.c", 1))
    refute holds?(event, is.("content.a.b.c", 1))
    refute holds?(event, is.("content.a\\.b.c", "1"))
    assert holds?(event, is.("content.yes", true))
    assert holds?(event, is.("content.no", nil))
    refute holds?(event, is.("content.nothing", nil))
    assert holds?(event, contains.("content.list", 2))
    refute holds?(event, contains.("content.list", "2"))
    refute holds?(event, contains.("content.yes", true))
  end

  test "how many are in the room, and a condition no one knows" do
    count = &%{"kind" => "room_member_count", "is" => &1}

    for is <- ["5", "==5", "<6", "<=5", ">4", ">=5"], do: assert(holds?(text("x"), count.(is)))
    for is <- ["4", "<5", ">5", "about 5", ""], do: refute(holds?(text("x"), count.(is)))
    refute holds?(text("x"), %{"kind" => "org.example.moon_phase"})
  end
end
