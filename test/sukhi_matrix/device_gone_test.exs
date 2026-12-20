# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.DeviceGoneTest do
  # sukhi says a device was signed out.
  use SukhiMatrix.DataCase, async: false

  import Plug.Test

  alias SukhiMatrix.Store.Keys, as: KeyStore

  @bob "@bob:sukhi.social"
  @path "/_sukhi/v1/users/bob/devices/BOBLAPTOP1"

  defp call(method, secret) do
    conn = conn(method, @path)

    conn =
      if secret,
        do:
          Plug.Conn.put_req_header(
            conn,
            "authorization",
            Plug.BasicAuth.encode_basic_auth("sukhi-matrix", secret)
          ),
        else: conn

    SukhiMatrix.Web.call(conn, [])
  end

  test "only sukhi may say so, and the device's keys go" do
    :ok = KeyStore.put_device_keys(@bob, "BOBLAPTOP1", %{"keys" => %{}})

    assert call(:delete, nil).status == 401
    assert call(:delete, "wrong").status == 401
    assert KeyStore.device_keys(@bob, "BOBLAPTOP1")

    assert call(:delete, "dev-secret").status == 200
    refute KeyStore.device_keys(@bob, "BOBLAPTOP1")
    # twice is fine
    assert call(:delete, "dev-secret").status == 200
  end
end
