# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Federation.Client do
  @moduledoc """
  Calling another server's Server-Server API as `me`: the request is signed
  with our key (`SukhiMatrix.Federation.XMatrix`) and handed to the transport
  (`SukhiMatrix.Federation.Transport`).

  `{:ok, body}` for a 2xx; `{:error, {:status, status, body}}` for another
  answer from the server; `{:error, reason}` when it did not answer.
  """

  alias SukhiMatrix.Federation.{Self, Transport, XMatrix}

  @type result :: {:ok, term()} | {:error, term()}

  @doc "Percent-encode one path segment (a room ID, a user ID, an event ID)."
  @spec seg(String.t()) :: String.t()
  def seg(s), do: URI.encode(s, &URI.char_unreserved?/1)

  @spec get(String.t(), String.t(), String.t(), map()) :: result()
  def get(me, dest, path, query \\ %{}), do: request(me, dest, "GET", path, query, :none)

  @spec put(String.t(), String.t(), String.t(), term(), map()) :: result()
  def put(me, dest, path, body, query \\ %{}), do: request(me, dest, "PUT", path, query, body)

  @spec post(String.t(), String.t(), String.t(), term()) :: result()
  def post(me, dest, path, body), do: request(me, dest, "POST", path, %{}, body)

  @doc false
  def request(me, dest, method, path, query, body) do
    uri = if query == %{}, do: path, else: path <> "?" <> encode_query(query)
    {_, key} = Self.signer(me).()
    auth = XMatrix.sign(method, uri, me, dest, body, key)

    request = %{
      method: method,
      uri: uri,
      headers: [{"authorization", auth}],
      body: body,
      origin: me,
      destination: dest
    }

    case Transport.deliver(request) do
      {:ok, %{status: status, body: body}} when status in 200..299 -> {:ok, body}
      {:ok, %{status: status, body: body}} -> {:error, {:status, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  # lists repeat the key (`ver=10&ver=11`)
  defp encode_query(query) do
    query
    |> Enum.flat_map(fn {k, v} -> for x <- List.wrap(v), do: {k, x} end)
    |> URI.encode_query()
  end
end
