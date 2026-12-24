# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Client.Devices do
  @moduledoc """
  A user's own devices (`/devices`). Each function answers `{status, body}`,
  as `SukhiMatrix.Client`'s do.

  A device is a sign-in at sukhi: a token granted for that device, live or
  still refreshable. So sukhi is asked for the list each time
  (`SukhiMatrix.Auth.Issuer.devices/1`) and nothing here keeps another. A
  device goes by its app's name until the user names it, and the names are
  kept here (`SukhiMatrix.Store.Devices`). When sukhi cannot be asked the
  answer is 503, never an empty list.

  Only one's own devices are listed or named: the endpoints take no user, so
  there is nothing else to check.

  Signing a device out needs the user to prove again that it is them, so it
  is done in sukhi's settings, and a client that asks is told to go there
  (`SukhiMatrix.AccountManagement`). Asking again once the device is gone is
  fine. sukhi then says that it is gone (`SukhiMatrix.Internal.device_gone/2`).

  An application service's user has no sign-in at sukhi: its one device is
  the service's own, and it cannot be signed out.
  """

  alias SukhiMatrix.AccountManagement
  alias SukhiMatrix.Auth
  alias SukhiMatrix.Auth.Issuer
  alias SukhiMatrix.Store.Devices, as: DeviceStore

  require Logger

  @type reply :: {pos_integer(), map()}

  @max_name 100

  @doc "`GET /devices`."
  @spec list(Auth.t()) :: reply()
  def list(%Auth{} = who) do
    with {:ok, devices} <- devices(who), do: {200, %{"devices" => devices}}
  end

  @doc "`GET /devices/{deviceId}`."
  @spec get(Auth.t(), String.t()) :: reply()
  def get(%Auth{} = who, device_id), do: find(who, device_id, &{200, &1})

  @doc "`PUT /devices/{deviceId}`: its `display_name`."
  @spec put(Auth.t(), String.t(), map()) :: reply()
  def put(%Auth{} = who, device_id, body) do
    with {:ok, name} <- name(body["display_name"]) do
      find(who, device_id, fn _device ->
        if name, do: :ok = DeviceStore.put_name(who.user_id, device_id, name)
        {200, %{}}
      end)
    end
  end

  @doc "`DELETE /devices/{deviceId}`: done in sukhi's settings; once the device is gone, fine."
  @spec delete(Auth.t(), String.t()) :: reply()
  def delete(%Auth{} = who, device_id),
    do: sign_out(who, [device_id], fn -> AccountManagement.delete_device_needed(device_id) end)

  @doc "`POST /delete_devices`: done in sukhi's settings; once every one is gone, fine."
  @spec delete_many(Auth.t(), map()) :: reply()
  def delete_many(%Auth{} = who, body) do
    ids = body["devices"]

    if is_list(ids) and Enum.all?(ids, &is_binary/1),
      do: sign_out(who, ids, &AccountManagement.delete_devices_needed/0),
      else: error(400, "M_BAD_JSON", "devices must be a list of device IDs")
  end

  defp sign_out(%Auth{appservice: id}, _ids, _needed) when id != nil,
    do: error(403, "M_FORBIDDEN", "An application service's device cannot be signed out")

  defp sign_out(who, ids, needed) do
    with {:ok, devices} <- devices(who) do
      if Enum.any?(devices, &(&1["device_id"] in ids)), do: needed.(), else: {200, %{}}
    end
  end

  defp find(who, device_id, answer) do
    with {:ok, devices} <- devices(who) do
      case Enum.find(devices, &(&1["device_id"] == device_id)) do
        nil -> error(404, "M_NOT_FOUND", "No such device")
        device -> answer.(device)
      end
    end
  end

  defp devices(%Auth{appservice: id} = who) when id != nil,
    do: {:ok, named([%{"device_id" => who.device_id}], who.user_id)}

  defp devices(%Auth{user_id: "@" <> rest = user_id}) do
    [username | _] = String.split(rest, ":", parts: 2)

    case Issuer.devices(username) do
      {:ok, devices} ->
        {:ok, named(devices, user_id)}

      {:error, reason} ->
        Logger.error("cannot ask sukhi about a user's devices: #{inspect(reason)}")
        error(503, "M_UNKNOWN", "Devices cannot be read right now")
    end
  end

  defp named(devices, user_id) do
    names = DeviceStore.names([user_id])

    Enum.map(devices, fn %{"device_id" => id} = device ->
      case names[{user_id, id}] do
        nil -> device
        name -> Map.put(device, "display_name", name)
      end
    end)
  end

  defp name(nil), do: {:ok, nil}

  defp name(name) when is_binary(name) and name != "" do
    if String.length(name) <= @max_name,
      do: {:ok, name},
      else: error(400, "M_INVALID_PARAM", "display_name is longer than #{@max_name} characters")
  end

  defp name(_), do: error(400, "M_INVALID_PARAM", "display_name must be a string")

  defp error(status, errcode, message), do: {status, %{"errcode" => errcode, "error" => message}}
end
