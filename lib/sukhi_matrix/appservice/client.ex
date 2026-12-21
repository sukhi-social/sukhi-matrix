# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.AppService.Client do
  @moduledoc """
  Calls to an application service (`{url}/_matrix/app/v1/...`), with its
  `hs_token` as `Authorization: Bearer`.

  Only the `url` of a registration is ever called, and only over https
  (http if `:allow_http_appservice` is set, for development). Redirects are not
  followed, and every call has a time limit. The address is not checked the
  way a remote server's is (`:federation_allow_private`): the registration is
  our own configuration and may well name a host on the same machine.

  Neither the token nor a body is logged or put in an error.
  """

  alias SukhiMatrix.AppService.Registration

  @connect_ms 5_000
  @receive_ms 15_000

  @type result :: {:ok, pos_integer(), term()} | {:error, :timeout | :not_configured | :failed}

  @spec get(Registration.t(), String.t()) :: result()
  def get(reg, path), do: request(reg, :get, path, :none)

  @spec put(Registration.t(), String.t(), map()) :: result()
  def put(reg, path, body), do: request(reg, :put, path, body)

  @spec post(Registration.t(), String.t(), map()) :: result()
  def post(reg, path, body), do: request(reg, :post, path, body)

  defp request(%Registration{url: nil}, _method, _path, _body), do: {:error, :not_configured}

  defp request(%Registration{url: url} = reg, method, path, body) do
    if allowed?(url) do
      options =
        [
          method: method,
          url: url <> "/_matrix/app/v1" <> path,
          auth: {:bearer, reg.hs_token},
          redirect: false,
          retry: false,
          receive_timeout: @receive_ms,
          connect_options: [timeout: @connect_ms],
          decode_body: false
        ] ++
          json(body) ++ Application.get_env(:sukhi_matrix, :appservice_req_options, [])

      case Req.request(options) do
        {:ok, %Req.Response{status: status, body: body}} -> {:ok, status, decode(body)}
        {:error, %{reason: :timeout}} -> {:error, :timeout}
        {:error, _} -> {:error, :failed}
      end
    else
      {:error, :not_configured}
    end
  end

  defp allowed?("https://" <> _), do: true

  defp allowed?("http://" <> _),
    do: Application.get_env(:sukhi_matrix, :allow_http_appservice, false)

  defp allowed?(_), do: false

  defp json(:none), do: []
  defp json(body), do: [json: body]

  defp decode(body) when is_binary(body) and byte_size(body) <= 1_000_000 do
    case JSON.decode(body) do
      {:ok, json} -> json
      _ -> %{}
    end
  end

  defp decode(_), do: %{}
end
