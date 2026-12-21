# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule Mix.Tasks.SukhiMatrix.Topics.Rebuild do
  @shortdoc "Make the topic index again from the events"
  @moduledoc """
  Make `matrix_topics` again from the events: of every room, or of one.

      mix sukhi_matrix.topics.rebuild
      mix sukhi_matrix.topics.rebuild '!room:sukhi.social'

  The index only holds what the events say, so this can be run at any time
  (it takes the stream lock while it works).
  """
  use Mix.Task

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.start")
    room = List.first(args)
    n = SukhiMatrix.Topics.rebuild(room)
    Mix.shell().info("#{n} topics")
  end
end
