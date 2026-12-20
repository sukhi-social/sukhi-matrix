# SPDX-License-Identifier: AGPL-3.0-or-later
defmodule SukhiMatrix.Media.Scrub do
  @moduledoc """
  Strip privacy-sensitive metadata from an uploaded image before we store
  it — no decode, no native dependency, only walking the bytes. A phone
  photo carries GPS coordinates, a capture time and the device model in its
  Exif block; none of that should leak just because someone shared a picture.

  What we drop:

    * **JPEG** — `APP1` (Exif and XMP), `APP13` (IPTC) and comments. `APP0`
      (JFIF) and `APP2` (ICC colour profile) are kept, so the image still
      renders with the right colours.
    * **PNG** — the `eXIf` chunk plus the textual chunks (`tEXt`,
      `zTXt`, `iTXt`).
    * **WebP** — the `EXIF` and `XMP ` chunks.

  In each, whatever follows the end of the image goes too (a second picture
  or a video, with metadata of its own), and so does a part cut short.

  Anything we don't recognise passes through unchanged. HEIC, AVIF, TIFF and
  GIF are not walked: that's a known gap.
  """

  @spec scrub(binary()) :: binary()
  # three bytes, so that random (encrypted) files are not taken for a JPEG
  def scrub(<<0xFF, 0xD8, 0xFF, _::binary>> = bytes) do
    <<0xFF, 0xD8, rest::binary>> = bytes
    IO.iodata_to_binary([<<0xFF, 0xD8>> | jpeg(rest)])
  end

  def scrub(<<0x89, "PNG\r\n", 0x1A, 0x0A, rest::binary>>) do
    IO.iodata_to_binary([<<0x89, "PNG\r\n", 0x1A, 0x0A>> | png(rest)])
  end

  def scrub(<<"RIFF", size::little-32, "WEBP", rest::binary>>) do
    body = binary_part(rest, 0, max(min(size - 4, byte_size(rest)), 0))
    chunks = IO.iodata_to_binary(webp(body))
    <<"RIFF", byte_size(chunks) + 4::little-32, "WEBP", chunks::binary>>
  end

  def scrub(bytes) when is_binary(bytes), do: bytes

  # ── JPEG ───────────────────────────────────────────────────────────────
  # APP1, APP13, COM
  @jpeg_strip [0xE1, 0xED, 0xFE]

  # a fill byte before a marker
  defp jpeg(<<0xFF, 0xFF, rest::binary>>), do: jpeg(<<0xFF, rest::binary>>)
  # the end of the image: nothing after it is kept
  defp jpeg(<<0xFF, 0xD9, _::binary>>), do: [<<0xFF, 0xD9>>]

  # markers with no length
  defp jpeg(<<0xFF, marker, rest::binary>>) when marker in 0xD0..0xD7 or marker == 0x01,
    do: [<<0xFF, marker>> | jpeg(rest)]

  # `len` counts itself (2 bytes) plus the payload
  defp jpeg(<<0xFF, marker, len::16, body::binary>>) when marker != 0 and len >= 2 do
    payload = len - 2

    case body do
      <<seg::binary-size(^payload), next::binary>> ->
        cond do
          marker in @jpeg_strip ->
            jpeg(next)

          # Start-Of-Scan: the coded image follows, with no length of its own
          marker == 0xDA ->
            {scan, rest} = scan(next, 0)
            [<<0xFF, marker, len::16, seg::binary>>, scan | jpeg(rest)]

          true ->
            [<<0xFF, marker, len::16, seg::binary>> | jpeg(next)]
        end

      _ ->
        []
    end
  end

  # bytes that belong to no segment: on to the next that may start one
  defp jpeg(<<_, rest::binary>>) do
    case :binary.match(rest, <<0xFF>>) do
      {at, _} -> jpeg(binary_part(rest, at, byte_size(rest) - at))
      :nomatch -> []
    end
  end

  defp jpeg(<<>>), do: []

  # Split the coded data from the next marker. Within it 0xFF is followed by
  # 0x00 (a byte of data) or a restart marker.
  defp scan(data, from) do
    case :binary.match(data, <<0xFF>>, scope: {from, byte_size(data) - from}) do
      {at, _} ->
        case data do
          <<_::binary-size(^at), 0xFF, next, _::binary>>
          when next == 0 or next in 0xD0..0xD7 ->
            scan(data, at + 2)

          <<head::binary-size(^at), rest::binary>> ->
            {head, rest}
        end

      :nomatch ->
        {data, <<>>}
    end
  end

  # ── PNG ────────────────────────────────────────────────────────────────
  @png_strip ~w(eXIf tEXt zTXt iTXt)

  defp png(<<len::32, type::binary-size(4), body::binary>>) do
    case body do
      <<data::binary-size(^len), crc::binary-size(4), next::binary>> ->
        chunk = <<len::32, type::binary, data::binary, crc::binary>>

        cond do
          type == "IEND" -> [chunk]
          type in @png_strip -> png(next)
          true -> [chunk | png(next)]
        end

      _ ->
        []
    end
  end

  defp png(_), do: []

  # ── WebP ───────────────────────────────────────────────────────────────
  # A chunk of odd length is padded to an even one. `VP8X` says in its first
  # byte that there is Exif (0x08) or XMP (0x04).
  defp webp(<<type::binary-size(4), len::little-32, body::binary>>) do
    padded = len + rem(len, 2)

    case body do
      <<data::binary-size(^padded), next::binary>> ->
        cond do
          type in ["EXIF", "XMP "] ->
            webp(next)

          type == "VP8X" and len > 0 ->
            <<flags, rest::binary>> = data
            flags = Bitwise.band(flags, Bitwise.bnot(0x0C))
            [<<type::binary, len::little-32, flags, rest::binary>> | webp(next)]

          true ->
            [<<type::binary, len::little-32, data::binary>> | webp(next)]
        end

      _ ->
        []
    end
  end

  defp webp(_), do: []
end
