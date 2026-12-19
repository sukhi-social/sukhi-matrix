# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    sara = if SukhiMatrix.Rules.Sara.bin(), do: [SukhiMatrix.Rules.Sara], else: []

    children =
      [
        SukhiMatrix.Repo,
        {Oban, Application.fetch_env!(:sukhi_matrix, Oban)}
      ] ++ sara

    Supervisor.start_link(children, strategy: :one_for_one, name: SukhiMatrix.Supervisor)
  end
end
