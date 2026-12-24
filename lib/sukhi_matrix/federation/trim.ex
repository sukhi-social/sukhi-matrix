# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Federation.Trim do
  @moduledoc """
  Pull-federation's other half: old events of other servers' rooms are not
  kept. Run hourly (Oban cron, `config :sukhi_matrix, :trim`):

    * `history_days` (default 7): history fetched from other servers
      (`Federation.Backfill`) goes after this many days; a reader who comes
      back to it fetches it again;
    * `message_days` (default off): messages (not state) of the stream older
      than this go from rooms that some other server also holds. Off unless
      set: our own users' messages in such a room exist elsewhere only if
      sending them worked, and that is a policy to choose (docs/MIGRATION.md).
      State events are never dropped.

  Only whole rooms of other servers are touched: a room where every joined
  user is ours keeps everything.

  And, for every room, no more unread notifications than are worth counting
  (`SukhiMatrix.Notifications.trim/0`).
  """
  use Oban.Worker, queue: :federation, max_attempts: 3

  alias SukhiMatrix.Federation.Self
  alias SukhiMatrix.Store

  @day 24 * 60 * 60 * 1000

  @impl Oban.Worker
  def perform(_job) do
    now = System.system_time(:millisecond)
    config = Application.get_env(:sukhi_matrix, :trim, [])
    history = Keyword.get(config, :history_days, 7)
    messages = Keyword.get(config, :message_days)

    for room_id <- Store.rooms_with_history(),
        do: Store.drop_history(room_id, now - history * @day)

    if messages do
      for room_id <- Store.room_ids(),
          shared?(room_id),
          do: Store.drop_old_messages(room_id, now - messages * @day)
    end

    SukhiMatrix.Notifications.trim()
  end

  # some joined user is of another server
  defp shared?(room_id),
    do: Enum.any?(Store.joined_users(room_id), &(not Self.hosts?(Self.domain(&1) || "")))
end
