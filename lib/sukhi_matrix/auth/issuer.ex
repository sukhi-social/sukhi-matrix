# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.Auth.Issuer do
  @moduledoc """
  The one door to sukhi: its metadata document and token introspection
  (RFC 7662) as the authorization server, and its accounts' public profiles
  and Matrix devices. What sukhi has to serve is written in docs/SUKHI_OIDC.md.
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

  @table :sukhi_matrix_introspection
  @max_cached 10_000

  @doc "Make the table of kept introspection answers. Once, at start."
  @spec init_cache() :: :ok
  def init_cache do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    :ok
  end

  @doc "Forget every kept answer (a device was signed out)."
  @spec forget_tokens() :: :ok
  def forget_tokens do
    if :ets.whereis(@table) != :undefined, do: :ets.delete_all_objects(@table)
    :ok
  end

  @doc """
  Ask sukhi about an access token. The answer is its introspection body.

  An answer, active or not, is kept for `:introspection_ttl_ms` (default 10
  seconds; 0 keeps nothing), so a client's burst of requests, or a flood of
  made-up tokens, is one question to sukhi rather than many. Only answers are
  kept, never failures. A token revoked at sukhi may work that long more.
  """
  @spec introspect(String.t()) :: {:ok, map()} | {:error, term()}
  def introspect(token) do
    ttl = Application.get_env(:sukhi_matrix, :introspection_ttl_ms, 10_000)
    key = :crypto.hash(:sha256, token)

    case ttl > 0 and cached(key) do
      {:ok, body} ->
        {:ok, body}

      _ ->
        with {:ok, body} <- ask(token) do
          if ttl > 0, do: keep(key, body, ttl)
          {:ok, body}
        end
    end
  end

  defp cached(key) do
    with [{^key, until, body}] <- :ets.lookup(@table, key),
         true <- until > System.monotonic_time(:millisecond) do
      {:ok, body}
    else
      _ -> false
    end
  end

  defp keep(key, body, ttl) do
    if :ets.info(@table, :size) >= @max_cached, do: :ets.delete_all_objects(@table)
    :ets.insert(@table, {key, System.monotonic_time(:millisecond) + ttl, body})
  end

  defp ask(token) do
    with {:ok, %{"introspection_endpoint" => url}} <- metadata() do
      auth = {:basic, config(:client_id) <> ":" <> config(:client_secret)}

      case request(method: :post, url: url, auth: auth, form: [token: token]) do
        {:ok, %{status: 200, body: %{"active" => _} = body}} -> {:ok, body}
        {:ok, %{status: status}} -> {:error, {:introspection_status, status}}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc "A local account's `display_name` and `avatar_url`."
  @spec profile(String.t()) :: {:ok, map()} | {:error, :not_found | term()}
  def profile(username) do
    case resource(username, "") do
      {:ok, %{status: 200, body: %{"username" => ^username} = body}} -> {:ok, body}
      {:ok, %{status: 404}} -> {:error, :not_found}
      {:ok, %{status: status}} -> {:error, {:profile_status, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The Matrix devices a local account is signed in on, as `/devices` shows
  them: `device_id`, and, where sukhi knows them, `display_name` (the app's
  name) and `last_seen_ts` (ms).
  """
  @spec devices(String.t()) :: {:ok, [map()]} | {:error, :not_found | term()}
  def devices(username) do
    case resource(username, "/devices") do
      {:ok, %{status: 200, body: %{"username" => ^username, "devices" => devices}}}
      when is_list(devices) ->
        {:ok, for(%{"device_id" => id} = d when is_binary(id) <- devices, do: device(d))}

      {:ok, %{status: 404}} ->
        {:error, :not_found}

      {:ok, %{status: status}} ->
        {:error, {:devices_status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp device(device) do
    device
    |> Map.take(["device_id", "display_name", "last_seen_ts"])
    |> Map.reject(fn {_, v} -> v == nil end)
  end

  # What sukhi keeps about one of its accounts, for this client alone.
  defp resource(username, _part) when username in ["", ".", ".."], do: {:error, :not_found}

  defp resource(username, part) do
    name = URI.encode(username, &URI.char_unreserved?/1)
    auth = {:basic, config(:client_id) <> ":" <> config(:client_secret)}
    request(method: :get, url: origin() <> "/oauth/resource/users/" <> name <> part, auth: auth)
  end

  @doc """
  The bytes and content type of a file sukhi serves. Only from sukhi's own
  origin: a URL that points elsewhere is not fetched.
  """
  @spec file(String.t()) :: {:ok, binary(), String.t() | nil} | {:error, term()}
  def file(url) do
    with true <- same_origin?(url, config(:issuer)),
         {:ok, %{status: 200} = response} <- request(method: :get, url: url, raw: true) do
      {:ok, response.body, response |> Req.Response.get_header("content-type") |> List.first()}
    else
      false -> {:error, :elsewhere}
      {:ok, %{status: status}} -> {:error, {:file_status, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "sukhi's address (`SUKHI_ISSUER`), with no slash at the end."
  @spec origin() :: String.t()
  def origin, do: String.trim_trailing(config(:issuer), "/")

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
