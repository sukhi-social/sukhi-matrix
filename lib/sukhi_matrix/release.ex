# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.Release do
  @moduledoc "What a release runs without Mix: `bin/sukhi_matrix eval`."

  @app :sukhi_matrix

  @doc "Bring the database up to this version's migrations."
  def migrate do
    Application.load(@app)

    for repo <- Application.fetch_env!(@app, :ecto_repos) do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end
  end
end
