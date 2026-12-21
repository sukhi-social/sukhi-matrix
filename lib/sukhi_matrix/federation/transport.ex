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
  @max_well_known 64 * 1024

  @impl true
  def deliver(request) do
    with {:ok, base} <- base_url(request.destination),
         {:ok, pin} <- allowed(base) do
      {url, connect} = pinned(base, pin)
      url = url <> request.uri

      options =
        [
          method: String.to_existing_atom(String.downcase(request.method)),
          url: url,
          headers: request.headers,
          redirect: false,
          retry: false,
          receive_timeout: @timeout_ms,
          max_redirects: 0,
          decode_body: false,
          into: bounded(@max_body)
        ] ++
          connect ++
          body(request.body) ++ Application.get_env(:sukhi_matrix, :federation_req_options, [])

      case Req.request(options) do
        {:ok, %Req.Response{status: status} = response} ->
          {:ok, %{status: status, body: decode(collected(response))}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # The address that was checked is the one connected to: the name is asked
  # again by nobody (a second answer could be a private address). The name
  # stays the Host, the SNI and the name the certificate is checked for.
  defp pinned(base, nil), do: {base, []}

  defp pinned(base, ip) do
    uri = URI.parse(base)

    {"https://" <> host_port(ip |> :inet.ntoa() |> to_string(), uri.port),
     [connect_options: [hostname: uri.host]]}
  end

  # The body is kept as it arrives, and the download stops past `limit`.
  defp bounded(limit) do
    fn {:data, data}, {req, resp} ->
      so_far = Req.Response.get_private(resp, :body, "")

      if byte_size(so_far) + byte_size(data) > limit do
        {:halt, {req, Req.Response.put_private(resp, :too_large, true)}}
      else
        {:cont, {req, Req.Response.put_private(resp, :body, so_far <> data)}}
      end
    end
  end

  defp collected(response) do
    if Req.Response.get_private(response, :too_large, false),
      do: :too_large,
      else: Req.Response.get_private(response, :body, "")
  end

  defp body(:none), do: []
  defp body(content), do: [json: content]

  defp decode(body) when is_binary(body) do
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
        decode_body: false,
        into: bounded(@max_well_known)
      ] ++
        Application.get_env(:sukhi_matrix, :federation_req_options, [])

    with {:ok, pin} <- allowed("https://" <> host),
         {url, connect} = pinned("https://" <> host, pin),
         opts = Keyword.put(opts, :url, url <> "/.well-known/matrix/server") ++ connect,
         {:ok, %Req.Response{status: 200} = response} <- Req.get(opts),
         body when is_binary(body) <- collected(response),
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

  # `{:ok, ip}`: the address to connect to (nil: the name may be used as it
  # is, an IP literal or a network of our own)
  defp allowed(base) do
    if Application.get_env(:sukhi_matrix, :federation_allow_private, false) do
      {:ok, nil}
    else
      host =
        base
        |> URI.parse()
        |> Map.fetch!(:host)
        |> String.trim_leading("[")
        |> String.trim_trailing("]")

      host |> addresses() |> check_addresses(literal_ip?(host))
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

  defp check_addresses([], _literal), do: {:error, :unresolvable}

  defp check_addresses([ip | _] = ips, literal) do
    cond do
      Enum.any?(ips, &private?/1) -> {:error, :private_address}
      literal -> {:ok, nil}
      true -> {:ok, ip}
    end
  end

  @doc false
  def private?({127, _, _, _}), do: true
  def private?({10, _, _, _}), do: true
  def private?({192, 168, _, _}), do: true
  def private?({172, b, _, _}) when b in 16..31, do: true
  def private?({169, 254, _, _}), do: true
  def private?({100, b, _, _}) when b in 64..127, do: true
  def private?({0, _, _, _}), do: true
  # shared with nobody: benchmarking, IETF protocol assignments, multicast, reserved, broadcast
  def private?({198, b, _, _}) when b in 18..19, do: true
  def private?({192, 0, 0, _}), do: true
  def private?({a, _, _, _}) when a >= 224, do: true
  def private?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  def private?({0, 0, 0, 0, 0, 0, 0, 0}), do: true
  def private?({a, _, _, _, _, _, _, _}) when a in 0xFC00..0xFDFF, do: true
  def private?({a, _, _, _, _, _, _, _}) when a in 0xFE80..0xFEBF, do: true

  # multicast, 6to4 (an IPv4 address inside), NAT64 (likewise), Teredo
  def private?({a, _, _, _, _, _, _, _}) when a in 0xFF00..0xFFFF, do: true
  def private?({0x2002, hi, lo, _, _, _, _, _}), do: private?(v4(hi, lo))
  def private?({0x64, 0xFF9B, 0, 0, 0, 0, hi, lo}), do: private?(v4(hi, lo))
  def private?({0x2001, 0, _, _, _, _, _, _}), do: true

  def private?({0, 0, 0, 0, 0, 0xFFFF, hi, lo}),
    do: private?({div(hi, 256), rem(hi, 256), div(lo, 256), rem(lo, 256)})

  def private?(_), do: false

  defp v4(hi, lo), do: {div(hi, 256), rem(hi, 256), div(lo, 256), rem(lo, 256)}
end
