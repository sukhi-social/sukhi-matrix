# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Federation.XMatrix do
  @moduledoc """
  Request authentication between servers: the `Authorization: X-Matrix`
  header. Pure; the key comes in.

  https://spec.matrix.org/v1.16/server-server-api/#request-authentication

  The signed object is `{method, uri, origin, destination, content}`, where
  `uri` is the path and query as sent and `content` is the parsed body (left
  out when there is none). The signature goes in the header, not the body.
  """

  alias Polyjuice.Util.{Ed25519, JSON}

  @type params :: %{
          origin: String.t(),
          destination: String.t() | nil,
          key: String.t(),
          sig: String.t()
        }

  @doc "The object that is signed."
  @spec object(String.t(), String.t(), String.t(), String.t() | nil, term()) :: map()
  def object(method, uri, origin, destination, content) do
    base = %{"method" => method, "uri" => uri, "origin" => origin}
    base = if destination, do: Map.put(base, "destination", destination), else: base
    if content == :none, do: base, else: Map.put(base, "content", content)
  end

  @doc "The `Authorization` header value for a request we send."
  @spec sign(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          term(),
          Polyjuice.Util.SigningKey.t()
        ) ::
          String.t()
  def sign(method, uri, origin, destination, content, key) do
    {:ok, signed} = JSON.sign(object(method, uri, origin, destination, content), origin, key)
    [{key_id, sig}] = Map.to_list(signed["signatures"][origin])

    ~s(X-Matrix origin="#{origin}",destination="#{destination}",key="#{key_id}",sig="#{sig}")
  end

  @doc "Read the header: `{:ok, params}` or `:error`. Unknown parameters are ignored."
  @spec parse(String.t() | nil) :: {:ok, params()} | :error
  def parse(header) when is_binary(header) do
    with <<scheme::binary-size(8), " ", rest::binary>> <- String.trim_leading(header),
         true <- String.downcase(scheme) == "x-matrix",
         params = params(rest),
         %{"origin" => origin, "key" => key} <- params,
         sig when is_binary(sig) <- params["sig"] || params["signature"] do
      {:ok, %{origin: origin, destination: params["destination"], key: key, sig: sig}}
    else
      _ -> :error
    end
  end

  def parse(_), do: :error

  @pair ~r/([A-Za-z0-9_\-]+)\s*=\s*(?:"((?:[^"\\]|\\.)*)"|([^,\s"]*))/

  defp params(string) do
    for [name, quoted, token] <-
          Enum.map(Regex.scan(@pair, string, capture: :all_but_first), &pad/1),
        into: %{} do
      {String.downcase(name), if(quoted != "", do: unescape(quoted), else: token)}
    end
  end

  # a group that did not match is left off the end of the list
  defp pad(groups), do: groups ++ List.duplicate("", 3 - length(groups))

  defp unescape(s), do: String.replace(s, ~r/\\(.)/, "\\1")

  @doc """
  Does `params.sig` sign this request under `public_key` (unpadded base64)?
  `uri` is the request's path and query.
  """
  @spec verify?(params(), String.t(), String.t(), term(), String.t()) :: boolean()
  def verify?(params, method, uri, content, public_key) do
    "ed25519:" <> version = params.key

    object =
      method
      |> object(uri, params.origin, params.destination, content)
      |> Map.put("signatures", %{params.origin => %{params.key => params.sig}})

    JSON.signed?(object, params.origin, Ed25519.VerifyKey.from_base64(public_key, version))
  rescue
    _ -> false
  end
end
