# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.DataCase do
  @moduledoc "A test with the database, rolled back after."
  use ExUnit.CaseTemplate

  setup tags do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(SukhiMatrix.Repo, shared: not tags[:async])
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
  end
end
