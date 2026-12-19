# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.Auth.Issuer do
  @moduledoc """
  The one door to sukhi as the authorization server: its metadata document and
  token introspection (RFC 7662). What sukhi has to serve is written in
  docs/SUKHI_OIDC.md.
  """

  @cache {__MODULE__, :metadata}

  @doc """
  sukhi's discovery document, read once and kept. It is also the body of
  `GET /_matrix/client/v1/auth_metadata`: clients sign in at sukhi directly.
  """
  @spec metadata() :: {:ok, map()} | {:error, term()}
  def metadata do
    case :persistent_term.get(@cache, nil) do
      nil -> discover()
      metadata -> {:ok, metadata}
    end
  end

  @doc "Drop the kept discovery document."
  @spec forget() :: :ok
  def forget do
    _ = :persistent_term.erase(@cache)
    :ok
  end

  @doc "Ask sukhi about an access token. The answer is its introspection body."
  @spec introspect(String.t()) :: {:ok, map()} | {:error, term()}
  def introspect(token) do
    with {:ok, %{"introspection_endpoint" => url}} <- metadata() do
      auth = {:basic, config(:client_id) <> ":" <> config(:client_secret)}

      case request(method: :post, url: url, auth: auth, form: [token: token]) do
        {:ok, %{status: 200, body: %{"active" => _} = body}} -> {:ok, body}
        {:ok, %{status: status}} -> {:error, {:introspection_status, status}}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # Only a document that names the issuer we were told, and keeps the token
  # and our secret on that issuer's origin, is believed.
  defp discover do
    issuer = config(:issuer)
    url = String.trim_trailing(issuer, "/") <> "/.well-known/oauth-authorization-server"

    case request(method: :get, url: url) do
      {:ok, %{status: 200, body: %{"issuer" => ^issuer} = metadata}} ->
        if same_origin?(metadata["introspection_endpoint"], issuer) do
          :persistent_term.put(@cache, metadata)
          {:ok, metadata}
        else
          {:error, :bad_introspection_endpoint}
        end

      {:ok, %{status: 200}} ->
        {:error, :issuer_mismatch}

      {:ok, %{status: status}} ->
        {:error, {:discovery_status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp same_origin?(url, issuer) when is_binary(url) do
    a = URI.parse(url)
    b = URI.parse(issuer)
    {a.scheme, a.host, a.port} == {b.scheme, b.host, b.port}
  end

  defp same_origin?(_, _), do: false

  # No redirects: the secret and the token go only where discovery said.
  defp request(options) do
    [retry: false, redirect: false, receive_timeout: 5_000]
    |> Keyword.merge(options)
    |> Keyword.merge(Application.get_env(:sukhi_matrix, :req_options, []))
    |> Req.request()
  end

  defp config(key), do: :sukhi_matrix |> Application.fetch_env!(:oidc) |> Keyword.fetch!(key)
end
