# SPDX-License-Identifier: AGPL-3.0-or-later

defmodule SukhiMatrix.Web do
  @moduledoc """
  What every request passes before `SukhiMatrix.Plug` routes it: CORS (a web
  client is on another origin, and sends a Bearer token, never a cookie) and
  the reading of a JSON body, up to `@max_body` bytes. An upload's body is
  the file, whatever its type: it is left for `SukhiMatrix.Client.Media`.

  There is no rate limit here: it belongs to the proxy in front.
  """

  @behaviour Plug

  import Plug.Conn

  @max_body 1_000_000
  @parsers Plug.Parsers.init(
             parsers: [:json],
             pass: ["*/*"],
             json_decoder: JSON,
             length: @max_body
           )

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    conn =
      conn
      |> put_resp_header("access-control-allow-origin", "*")
      |> put_resp_header("x-content-type-options", "nosniff")

    case conn.method do
      "OPTIONS" -> preflight(conn)
      _ -> serve(Plug.Head.call(conn, []))
    end
  end

  defp preflight(conn) do
    conn
    |> put_resp_header("access-control-allow-methods", "GET, POST, PUT, DELETE, OPTIONS")
    |> put_resp_header(
      "access-control-allow-headers",
      "x-requested-with, content-type, authorization"
    )
    |> put_resp_header("access-control-max-age", "86400")
    |> send_resp(204, "")
  end

  defp serve(conn) do
    case parse(conn) do
      {:ok, conn} -> SukhiMatrix.Plug.call(conn, [])
      {:error, status, errcode, message} -> refuse(conn, status, errcode, message)
    end
  end

  defp parse(%Plug.Conn{path_info: ["_matrix", "media" | _]} = conn), do: {:ok, conn}

  defp parse(conn) do
    {:ok, Plug.Parsers.call(conn, @parsers)}
  rescue
    Plug.Parsers.ParseError -> {:error, 400, "M_NOT_JSON", "The body is not JSON"}
    Plug.Parsers.RequestTooLargeError -> {:error, 413, "M_TOO_LARGE", "The body is too large"}
  end

  defp refuse(conn, status, errcode, message) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(%{"errcode" => errcode, "error" => message}))
  end
end
