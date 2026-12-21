# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Federation.Auth do
  @moduledoc """
  Who is calling, for the Server-Server API: the `X-Matrix` header checked
  against the caller's keys (`SukhiMatrix.Federation.RemoteKeys`).

  The answer is `{:ok, %{origin: server, destination: our_name}}`, or the
  `{status, body}` to send. Nothing behind it asks again who the caller is.
  """

  alias SukhiMatrix.Federation.{RemoteKeys, Self, XMatrix}

  @type caller :: %{origin: String.t(), destination: String.t()}

  @doc """
  `request`: `method`, `uri` (path and query as received), the
  `authorization` header value, and `body` (the parsed JSON, or `:none`).
  """
  @spec verify(%{
          method: String.t(),
          uri: String.t(),
          authorization: String.t() | nil,
          body: term()
        }) :: {:ok, caller()} | {pos_integer(), map()}
  def verify(%{method: method, uri: uri, authorization: header, body: body}) do
    with {:ok, params} <- parse(header),
         {:ok, me} <- destination(params),
         :ok <- not_us(params.origin),
         {:ok, key} <- key(me, params),
         true <- signed?(params, method, uri, body, key) || {:error, "Bad signature"} do
      {:ok, %{origin: params.origin, destination: me}}
    else
      {:error, message} -> unauthorized(message)
    end
  end

  # An empty body may be one that was never sent, or a `{}` that was.
  defp signed?(params, method, uri, body, key) do
    XMatrix.verify?(params, method, uri, body, key) or
      (body == %{} and XMatrix.verify?(params, method, uri, :none, key))
  end

  defp parse(header) do
    case XMatrix.parse(header) do
      {:ok, params} -> {:ok, params}
      :error -> {:error, "Missing or malformed X-Matrix authorization"}
    end
  end

  # Without `destination` (servers before v1.3) the request is taken as ours.
  defp destination(%{destination: nil}), do: {:ok, Self.default()}

  defp destination(%{destination: name}) do
    if Self.hosts?(name), do: {:ok, name}, else: {:error, "Wrong destination"}
  end

  defp not_us(origin),
    do: if(Self.hosts?(origin), do: {:error, "Origin is this server"}, else: :ok)

  defp key(me, %{origin: origin, key: key_id}) do
    case RemoteKeys.get(me, origin, key_id) do
      {:ok, key} -> {:ok, key}
      {:error, _} -> {:error, "No such key for #{origin}"}
    end
  end

  defp unauthorized(message),
    do: {401, %{"errcode" => "M_UNAUTHORIZED", "error" => message}}
end
