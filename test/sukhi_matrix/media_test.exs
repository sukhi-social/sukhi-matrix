# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.MediaTest do
  # The content repository, over a directory; S3 is played by Req.Test.
  use SukhiMatrix.DataCase, async: false

  import Plug.Test

  alias SukhiMatrix.Auth
  alias SukhiMatrix.Client.Media
  alias SukhiMatrix.Media.Storage

  @alice %Auth{user_id: "@alice:sukhi.social", device_id: "ALICEPHONE", sub: "sub"}

  setup do
    prev = Application.fetch_env!(:sukhi_matrix, :media)
    dir = Path.join(System.tmp_dir!(), "smx-media-#{System.unique_integer([:positive])}")
    Application.put_env(:sukhi_matrix, :media, {:dir, dir})

    on_exit(fn ->
      Application.put_env(:sukhi_matrix, :media, prev)
      File.rm_rf!(dir)
    end)

    %{dir: dir}
  end

  defp upload(bytes, type, query \\ "") do
    conn(:post, "/_matrix/media/v3/upload" <> query, bytes)
    |> Plug.Conn.put_req_header("content-type", type)
    |> Media.upload(@alice)
  end

  defp upload!(bytes, type, query \\ "") do
    assert {_, {200, %{"content_uri" => "mxc://sukhi.social/" <> id}}} =
             upload(bytes, type, query)

    id
  end

  defp download(id, name \\ nil),
    do: Media.download(conn(:get, "/"), @alice, "sukhi.social", id, name)

  defp header(conn, name), do: Plug.Conn.get_resp_header(conn, name)

  test "config says how large a file may be" do
    assert {200, %{"m.upload.size" => 8_388_608}} = Media.config(@alice)
  end

  test "a file uploaded is downloaded as it was, under its type, as data and not a page" do
    id = upload!("こんにちは", "text/plain; charset=utf-8", "?filename=memo.txt")

    sent = download(id)
    assert sent.status == 200
    assert sent.resp_body == "こんにちは"
    assert header(sent, "content-type") == ["text/plain"]
    assert header(sent, "content-disposition") == ["attachment; filename*=UTF-8''memo.txt"]
    assert header(sent, "content-security-policy") == ["default-src 'none'; sandbox"]

    assert header(download(id, "other.txt"), "content-disposition") == [
             "attachment; filename*=UTF-8''other.txt"
           ]
  end

  test "an image is shown, without its metadata; SVG and odd types are downloads" do
    png = <<0x89, "PNG\r\n", 0x1A, 0x0A>>
    text = <<3::32, "tEXt", "gps", 0::32>>
    end_chunk = <<0::32, "IEND", 0::32>>

    sent = download(upload!(png <> text <> end_chunk, "image/png"))
    assert sent.resp_body == png <> end_chunk
    assert header(sent, "content-disposition") == ["inline"]

    assert header(download(upload!("<svg/>", "image/svg+xml")), "content-disposition") == [
             "attachment"
           ]

    odd = download(upload!("x", "nonsense"))
    assert header(odd, "content-type") == ["application/octet-stream"]
  end

  test "empty and too large are refused" do
    assert {_, {400, %{"errcode" => "M_BAD_JSON"}}} = upload("", "text/plain")

    huge = :binary.copy("a", 8 * 1024 * 1024 + 1)
    assert {_, {413, %{"errcode" => "M_TOO_LARGE"}}} = upload(huge, "text/plain")
  end

  test "another server's file, an unknown ID, and a name that is no ID are not found" do
    id = upload!("x", "text/plain")
    missing = {404, %{"errcode" => "M_NOT_FOUND", "error" => "No such file"}}

    assert Media.download(conn(:get, "/"), @alice, "matrix.org", id) == missing
    assert download("nothing") == missing
    assert download("../../etc/passwd") == missing
  end

  test "a record whose file is gone is not found", %{dir: dir} do
    id = upload!("x", "text/plain")
    File.rm!(Path.join(dir, id))
    assert {404, _} = download(id)
  end

  test "S3: signed requests, path-style, bytes left as they are" do
    Application.put_env(
      :sukhi_matrix,
      :media,
      {:s3,
       endpoint: "http://s3.test:9000/",
       bucket: "matrix",
       region: "us-east-1",
       access_key_id: "key",
       secret_access_key: "secret",
       req_options: [plug: {Req.Test, Storage}]}
    )

    test = self()

    Req.Test.stub(Storage, fn conn ->
      assert ["AWS4-HMAC-SHA256 Credential=key/" <> _] =
               Plug.Conn.get_req_header(conn, "authorization")

      case {conn.method, conn.request_path} do
        {"PUT", "/matrix/abc"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test, {:put, body})
          Plug.Conn.send_resp(conn, 200, "")

        {"GET", "/matrix/abc"} ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, ~s({"a":1}))

        {"GET", "/matrix/gone"} ->
          Plug.Conn.send_resp(conn, 404, "")

        _ ->
          Plug.Conn.send_resp(conn, 500, "")
      end
    end)

    assert :ok = Storage.put("abc", <<1, 2, 3>>)
    assert_received {:put, <<1, 2, 3>>}
    assert {:ok, ~s({"a":1})} = Storage.get("abc")
    assert {:error, :not_found} = Storage.get("gone")

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, {:status, 500}} = Storage.get("broken")
    end)
  end
end
