# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.DataCase do
  @moduledoc "A test with the database, rolled back after."
  use ExUnit.CaseTemplate

  setup tags do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(SukhiMatrix.Repo, shared: not tags[:async])
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    # sukhi has nobody and nothing, unless a test says otherwise
    Req.Test.stub(SukhiMatrix.Auth, &Plug.Conn.send_resp(&1, 404, ""))
    :ok
  end
end
