# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    sara = if SukhiMatrix.Rules.Sara.bin(), do: [SukhiMatrix.Rules.Sara], else: []

    # no port in tests: they call the plugs themselves
    web =
      case Application.get_env(:sukhi_matrix, :http_port) do
        nil -> []
        port -> [{Bandit, plug: SukhiMatrix.Web, port: port}]
      end

    children =
      [
        SukhiMatrix.Repo,
        {Oban, Application.fetch_env!(:sukhi_matrix, Oban)}
      ] ++ SukhiMatrix.Room.children() ++ sara ++ web

    Supervisor.start_link(children, strategy: :one_for_one, name: SukhiMatrix.Supervisor)
  end
end
