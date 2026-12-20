# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Client.Media do
  @moduledoc """
  The Matrix content repository (Client-Server API, "Content repository"),
  over this server's own files (`SukhiMatrix.Media`).

  Served: `POST /_matrix/media/v3/upload` and, signed in as the spec now
  asks, `GET /_matrix/client/v1/media/config`, `download` and `thumbnail`.
  A thumbnail is the file itself: nothing is resized yet. The old
  unauthenticated `/_matrix/media/v3/download` is not served (the spec froze
  it in v1.11).

  A file goes out as data, never as a page of this origin (which is sukhi's
  too): a sandboxing CSP, no sniffing, and anything that is not plainly an
  image, a video or a sound is a download, so an uploaded `.html` or `.svg`
  cannot run script.
  """

  import Plug.Conn

  alias SukhiMatrix.Auth
  alias SukhiMatrix.Media

  @doc "`GET /_matrix/client/v1/media/config`."
  @spec config(Auth.t()) :: {200, map()}
  def config(%Auth{}), do: {200, %{"m.upload.size" => Media.max_bytes()}}

  @doc """
  `POST /_matrix/media/v3/upload`: the body is the file, `filename` in the
  query its name, `Content-Type` its type.
  """
  @spec upload(Plug.Conn.t(), Auth.t()) :: {Plug.Conn.t(), {pos_integer(), map()}}
  def upload(conn, %Auth{user_id: user_id}) do
    case read_body(conn, length: Media.max_bytes(), read_length: 1_000_000) do
      {:ok, "", conn} ->
        {conn, error(400, "M_BAD_JSON", "The file is empty")}

      {:ok, bytes, conn} ->
        type = conn |> get_req_header("content-type") |> List.first()
        filename = fetch_query_params(conn).query_params["filename"]
        {conn, store(user_id, bytes, type, filename)}

      {:more, _partial, conn} ->
        {conn, error(413, "M_TOO_LARGE", "The file is larger than #{Media.max_bytes()} bytes")}

      {:error, _} ->
        {conn, error(400, "M_UNKNOWN", "The file could not be read")}
    end
  end

  defp store(user_id, bytes, type, filename) do
    case Media.store(user_id, bytes, type, filename) do
      {:ok, media_id} ->
        {200, %{"content_uri" => "mxc://" <> SukhiMatrix.server_name() <> "/" <> media_id}}

      {:error, :quota} ->
        error(400, "M_RESOURCE_LIMIT_EXCEEDED", "You have no room for more files")

      {:error, _} ->
        error(500, "M_UNKNOWN", "The file could not be stored")
    end
  end

  @doc """
  `GET /_matrix/client/v1/media/download/{serverName}/{mediaId}[/{fileName}]`
  and `.../thumbnail/...`: the file, or an error to send as JSON.
  """
  @spec download(Plug.Conn.t(), Auth.t(), String.t(), String.t(), String.t() | nil) ::
          Plug.Conn.t() | {pos_integer(), map()}
  def download(conn, %Auth{}, server_name, media_id, file_name \\ nil) do
    # Until federation, a file of another server is not one we have.
    with true <- server_name == SukhiMatrix.server_name(),
         {:ok, record, bytes} <- Media.fetch(media_id) do
      send_file_body(conn, bytes, record.content_type, file_name || record.filename)
    else
      false -> not_found()
      {:error, :not_found} -> not_found()
      {:error, _} -> error(502, "M_UNKNOWN", "The file could not be read just now")
    end
  end

  defp send_file_body(conn, bytes, type, filename) do
    conn
    |> put_resp_content_type(type, nil)
    # an mxc URI names one file forever
    |> put_resp_header("cache-control", "private, max-age=31536000, immutable")
    |> put_resp_header("content-security-policy", "default-src 'none'; sandbox")
    |> put_resp_header("x-content-type-options", "nosniff")
    # a web client on another origin shows it
    |> put_resp_header("cross-origin-resource-policy", "cross-origin")
    |> put_resp_header("content-disposition", disposition(type, filename))
    |> send_resp(200, bytes)
  end

  defp disposition(type, filename) do
    case filename && String.valid?(filename) do
      true -> kind(type) <> "; filename*=UTF-8''" <> URI.encode(filename, &URI.char_unreserved?/1)
      _ -> kind(type)
    end
  end

  defp kind("image/svg+xml"), do: "attachment"
  defp kind("image/" <> _), do: "inline"
  defp kind("video/" <> _), do: "inline"
  defp kind("audio/" <> _), do: "inline"
  defp kind(_), do: "attachment"

  defp not_found, do: error(404, "M_NOT_FOUND", "No such file")
  defp error(status, errcode, message), do: {status, %{"errcode" => errcode, "error" => message}}
end
