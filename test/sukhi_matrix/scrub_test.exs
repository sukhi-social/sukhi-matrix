# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.ScrubTest do
  use ExUnit.Case, async: true

  alias SukhiMatrix.Media.Scrub

  @secret "Exif\0\0GPS-SECRET"
  @soi <<0xFF, 0xD8>>
  @eoi <<0xFF, 0xD9>>
  # a segment that is kept, and a scan holding a stuffed byte and a restart
  @app0 <<0xFF, 0xE0, 6::16, "JFIF">>
  @scan <<0xFF, 0xDA, 2::16, 1, 0xFF, 0x00, 2, 0xFF, 0xD0, 3>>

  defp segment(marker), do: <<0xFF, marker, byte_size(@secret) + 2::16, @secret::binary>>
  defp kept, do: @soi <> @app0 <> @scan <> @eoi

  test "a JPEG keeps its picture and loses the rest" do
    assert Scrub.scrub(kept()) == kept()

    for dirty <- [
          @soi <> segment(0xE1) <> @app0 <> @scan <> @eoi,
          # fill bytes before a marker
          @soi <> <<0xFF, 0xFF>> <> segment(0xE1) <> @app0 <> @scan <> @eoi,
          # IPTC and a comment
          @soi <> segment(0xED) <> segment(0xFE) <> @app0 <> @scan <> @eoi,
          # between scans, and after the end
          @soi <> @app0 <> @scan <> segment(0xE1) <> @eoi,
          kept() <> @soi <> segment(0xE1) <> @eoi
        ] do
      refute Scrub.scrub(dirty) =~ "GPS-SECRET"
      assert Scrub.scrub(dirty) == kept()
    end
  end

  test "a part cut short is dropped, not kept" do
    cut = @soi <> @app0 <> binary_part(segment(0xE1), 0, 12)
    assert Scrub.scrub(cut) == @soi <> @app0
  end

  test "a PNG ends at IEND" do
    png = <<0x89, "PNG\r\n", 0x1A, 0x0A, 0::32, "IEND", 0::32>>
    assert Scrub.scrub(png <> "GPS-SECRET") == png
  end

  test "a WebP loses its Exif and XMP, and says so" do
    chunk = fn type, data ->
      pad = :binary.copy(<<0>>, rem(byte_size(data), 2))
      <<type::binary, byte_size(data)::little-32, data::binary, pad::binary>>
    end

    webp = fn chunks ->
      <<"RIFF", byte_size(chunks) + 4::little-32, "WEBP", chunks::binary>>
    end

    image = chunk.("VP8 ", "pix")

    dirty =
      chunk.("VP8X", <<0x1C, 0::72>>) <>
        image <> chunk.("EXIF", "GPS-SECRET!") <> chunk.("XMP ", "GPS-SECRET")

    assert Scrub.scrub(webp.(dirty) <> "GPS-SECRET") ==
             webp.(chunk.("VP8X", <<0x10, 0::72>>) <> image)
  end

  test "what is no image is left as it is" do
    for bytes <- ["hello", <<0xFF, 0xD8, 0x00, 1, 2, 3>>, ""] do
      assert Scrub.scrub(bytes) == bytes
    end
  end
end
