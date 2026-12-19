# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.RepoTest do
  use ExUnit.Case, async: true

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(SukhiMatrix.Repo)
  end

  test "uses its own database, with Oban's table" do
    assert %{rows: [["sukhi_matrix_" <> _, "oban_jobs"]]} =
             SukhiMatrix.Repo.query!("select current_database(), to_regclass('oban_jobs')::text")
  end
end
