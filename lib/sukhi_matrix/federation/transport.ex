# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Federation.Transport do
  @moduledoc """
  How a request reaches another server: the one seam between federation and
  the network. A request is already signed (its `Authorization` header is
  set) when it gets here, and what comes back is read the same way whatever
  carried it, so a transport adds nothing the real path lacks.

    * `SukhiMatrix.Federation.Transport.Http`: HTTPS to the server's address.
    * `SukhiMatrix.Federation.Transport.Loopback`: a function call into a
      handler registered for the destination. For tests, and for virtual
      servers that share one process: the handler is the receiving side's
      `SukhiMatrix.Federation.Inbound.handle/2`, which verifies the signature
      like any other request. There is no shortcut for "the other server is
      us".

  The transport in use is `config :sukhi_matrix, :federation_transport`.
  """

  @type request :: %{
          method: String.t(),
          # path and query, as signed
          uri: String.t(),
          headers: [{String.t(), String.t()}],
          # the decoded JSON body, or :none
          body: term(),
          origin: String.t(),
          destination: String.t()
        }

  @type response :: %{status: non_neg_integer(), body: term()}

  @callback deliver(request()) :: {:ok, response()} | {:error, term()}

  @doc "The transport in use."
  @spec current() :: module()
  def current,
    do: Application.get_env(:sukhi_matrix, :federation_transport, __MODULE__.Http)

  @spec deliver(request()) :: {:ok, response()} | {:error, term()}
  def deliver(request), do: current().deliver(request)
end

defmodule SukhiMatrix.Federation.Transport.Loopback do
  @moduledoc """
  Hands a request to a function registered for its destination
  (`register/2`), in this process. See `SukhiMatrix.Federation.Transport`.
  """
  @behaviour SukhiMatrix.Federation.Transport

  @key :federation_loopback

  @doc "Requests for `destination` go to `handler.(request) :: {status, body}`."
  @spec register(String.t(), (map() -> {non_neg_integer(), term()})) :: :ok
  def register(destination, handler) when is_function(handler, 1) do
    Application.put_env(:sukhi_matrix, @key, Map.put(handlers(), destination, handler))
  end

  @doc "Forget every handler."
  @spec reset() :: :ok
  def reset, do: Application.put_env(:sukhi_matrix, @key, %{})

  defp handlers, do: Application.get_env(:sukhi_matrix, @key, %{})

  @impl true
  def deliver(%{destination: destination} = request) do
    case handlers() do
      %{^destination => handler} ->
        {status, body} = handler.(request)
        {:ok, %{status: status, body: JSON.decode!(JSON.encode!(body))}}

      _ ->
        {:error, :unreachable}
    end
  end
end

defmodule SukhiMatrix.Federation.Transport.Http do
  @moduledoc """
  HTTPS to another server (Server-Server API, "Server discovery"): an IP
  literal or a name with a port is used as it is; otherwise
  `/.well-known/matrix/server` is asked, and port 8448 is the last resort.
  SRV records are not read yet.

  A name that is, or resolves to, a loopback, private or link-local address
  is refused (`:federation_allow_private` turns that off, for a local
  network of servers): a request for a name someone else chose must not reach
  our own network. Redirects are not followed.
  """
  @behaviour SukhiMatrix.Federation.Transport

  @timeout_ms 10_000
  @max_body 50 * 1024 * 1024

  @impl true
  def deliver(request) do
    with {:ok, base} <- base_url(request.destination),
         :ok <- allowed(base) do
      url = base <> request.uri

      options =
        [
          method: String.to_existing_atom(String.downcase(request.method)),
          url: url,
          headers: request.headers,
          redirect: false,
          retry: false,
          receive_timeout: @timeout_ms,
          max_redirects: 0,
          decode_body: false
        ] ++ body(request.body) ++ Application.get_env(:sukhi_matrix, :federation_req_options, [])

      case Req.request(options) do
        {:ok, %Req.Response{status: status, body: body}} ->
          {:ok, %{status: status, body: decode(body)}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp body(:none), do: []
  defp body(content), do: [json: content]

  defp decode(body) when is_binary(body) and byte_size(body) <= @max_body do
    case JSON.decode(body) do
      {:ok, json} -> json
      _ -> %{}
    end
  end

  defp decode(_), do: %{}

  @doc "Where `destination` is reached: `https://host:port`."
  @spec base_url(String.t()) :: {:ok, String.t()} | {:error, term()}
  def base_url(destination) do
    case split(destination) do
      {host, port} when is_integer(port) ->
        {:ok, "https://" <> host_port(host, port)}

      {host, nil} ->
        if literal_ip?(host),
          do: {:ok, "https://" <> host_port(host, 8448)},
          else: well_known(host)

      :error ->
        {:error, :bad_server_name}
    end
  end

  defp well_known(host) do
    opts =
      [
        url: "https://#{host}/.well-known/matrix/server",
        redirect: false,
        retry: false,
        receive_timeout: @timeout_ms,
        decode_body: false
      ] ++
        Application.get_env(:sukhi_matrix, :federation_req_options, [])

    with :ok <- allowed("https://" <> host),
         {:ok, %Req.Response{status: 200, body: body}} when is_binary(body) <- Req.get(opts),
         {:ok, %{"m.server" => delegated}} when is_binary(delegated) <- JSON.decode(body),
         {dhost, dport} when dhost != "" <- split(delegated) do
      {:ok, "https://" <> host_port(dhost, dport || 8448)}
    else
      _ -> {:ok, "https://" <> host_port(host, 8448)}
    end
  end

  defp host_port(host, port) do
    if String.contains?(host, ":"), do: "[#{host}]:#{port}", else: "#{host}:#{port}"
  end

  # `host`, `host:port`, `[v6]`, `[v6]:port`
  defp split("[" <> rest) do
    case String.split(rest, "]", parts: 2) do
      [host, ""] -> {host, nil}
      [host, ":" <> port] -> port(host, port)
      _ -> :error
    end
  end

  defp split(name) do
    case String.split(name, ":") do
      [host] when host != "" -> {host, nil}
      [host, port] when host != "" -> port(host, port)
      _ -> :error
    end
  end

  defp port(host, port) do
    case Integer.parse(port) do
      {n, ""} when n in 1..65_535 -> {host, n}
      _ -> :error
    end
  end

  defp literal_ip?(host), do: match?({:ok, _}, :inet.parse_address(String.to_charlist(host)))

  defp allowed(base) do
    if Application.get_env(:sukhi_matrix, :federation_allow_private, false) do
      :ok
    else
      host =
        base
        |> URI.parse()
        |> Map.fetch!(:host)
        |> String.trim_leading("[")
        |> String.trim_trailing("]")

      addresses(host) |> check_addresses()
    end
  end

  defp addresses(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, ip} ->
        [ip]

      _ ->
        v4 =
          case :inet.getaddrs(String.to_charlist(host), :inet),
            do: (
              {:ok, l} -> l
              _ -> []
            )

        v6 =
          case :inet.getaddrs(String.to_charlist(host), :inet6),
            do: (
              {:ok, l} -> l
              _ -> []
            )

        v4 ++ v6
    end
  end

  defp check_addresses([]), do: {:error, :unresolvable}

  defp check_addresses(ips),
    do: if(Enum.any?(ips, &private?/1), do: {:error, :private_address}, else: :ok)

  @doc false
  def private?({127, _, _, _}), do: true
  def private?({10, _, _, _}), do: true
  def private?({192, 168, _, _}), do: true
  def private?({172, b, _, _}) when b in 16..31, do: true
  def private?({169, 254, _, _}), do: true
  def private?({100, b, _, _}) when b in 64..127, do: true
  def private?({0, _, _, _}), do: true
  def private?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  def private?({0, 0, 0, 0, 0, 0, 0, 0}), do: true
  def private?({a, _, _, _, _, _, _, _}) when a in 0xFC00..0xFDFF, do: true
  def private?({a, _, _, _, _, _, _, _}) when a in 0xFE80..0xFEBF, do: true

  def private?({0, 0, 0, 0, 0, 0xFFFF, hi, lo}),
    do: private?({div(hi, 256), rem(hi, 256), div(lo, 256), rem(lo, 256)})

  def private?(_), do: false
end
