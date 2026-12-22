defmodule PhxMediaLibrary.FileMetadata.Jpeg do
  @moduledoc false
  # A JPEG is a list of segments (tables, metadata), then the picture. Phones
  # append further images after it: an HDR gain map, a preview, or the video
  # of a motion photo, each with metadata of its own.

  alias PhxMediaLibrary.FileMetadata

  @xmp "http://ns.adobe.com/xap/1.0/\0"
  # XMP over 64 KB goes on in these.
  @xmp_extension "http://ns.adobe.com/xmp/extension/\0"
  @max_parts FileMetadata.max_parts()

  # A gain map, a preview, and room for more.
  @max_images 16
  @max_parts_of_these 5_000

  # The extension's id, full length and offset, before its part of the text.
  @extension_header byte_size(@xmp_extension) + 40

  @spec strip(binary(), [FileMetadata.part()]) :: {:ok, iodata()} | {:error, :malformed}
  def strip(content, parts), do: strip(content, parts, @max_images)

  defp strip(<<0xFF, 0xD8, rest::binary>>, parts, images) do
    max_parts = if images == @max_images, do: @max_parts, else: @max_parts_of_these

    with {:ok, segments, trailer} <- segments(rest, [], max_parts) do
      context = %{
        parts: parts,
        images: images - 1,
        metadata?: :metadata in parts,
        gps?: :gps in parts,
        extension_gps?: extension_gps?(segments),
        credentials_gps?: credentials_gps?(segments)
      }

      {:ok, [<<0xFF, 0xD8>>, edit(segments, context), trailer(trailer, context)]}
    end
  end

  # A segment is {marker, payload}, or {:raw, bytes} for the picture.
  defp segments(_too_many, _acc, 0), do: {:error, :malformed}

  # Any number of FF may come before a marker.
  defp segments(<<0xFF, rest::binary>>, acc, left) when binary_part(rest, 0, 1) == <<0xFF>>,
    do: segments(rest, acc, left)

  defp segments(<<0xFF, 0xD9, trailer::binary>>, acc, _left),
    do: {:ok, Enum.reverse(acc, [{:raw, <<0xFF, 0xD9>>}]), trailer}

  defp segments(<<0xFF, 0xDA, _::binary>> = picture, acc, left),
    do: picture(picture, 0, acc, left)

  defp segments(<<0xFF, marker, rest::binary>>, acc, left)
       when marker == 0x01 or marker in 0xD0..0xD7,
       do: segments(rest, [{:raw, <<0xFF, marker>>} | acc], left - 1)

  defp segments(<<0xFF, marker, size::16, rest::binary>>, acc, left)
       when marker >= 0xC0 and size >= 2 and byte_size(rest) >= size - 2 do
    <<payload::binary-size(^size - 2), rest::binary>> = rest
    segments(rest, [{marker, payload} | acc], left - 1)
  end

  # Stray bytes, which readers skip up to the next marker.
  defp segments(<<first, second, _::binary>> = junk, acc, left)
       when first != 0xFF or second < 0xC0 do
    case :binary.match(junk, <<0xFF>>, scope: {1, byte_size(junk) - 1}) do
      {at, 1} -> segments(binary_part(junk, at, byte_size(junk) - at), acc, left - 1)
      :nomatch -> {:error, :malformed}
    end
  end

  defp segments(_other, _acc, _left), do: {:error, :malformed}

  # From where the picture starts, all bytes are its own, damaged ones too, up
  # to its end or to a segment with metadata between two scans.
  defp picture(_data, _from, _acc, 0), do: {:error, :malformed}

  defp picture(data, from, acc, left) do
    case next_segment(data, from) do
      {:end, at} ->
        <<picture::binary-size(^at + 2), trailer::binary>> = data
        {:ok, Enum.reverse(acc, [{:raw, picture}]), trailer}

      {:metadata, marker, at, stop} ->
        picture = binary_part(data, 0, at)
        payload = binary_part(data, at + 4, stop - at - 4)
        rest = binary_part(data, stop, byte_size(data) - stop)
        picture(rest, 0, [{marker, payload}, {:raw, picture} | acc], left - 1)

      # Cut off: shown as far as it goes, or up to the video of a motion photo.
      :none ->
        video = video_start(data)
        <<picture::binary-size(^video), trailer::binary>> = data
        {:ok, Enum.reverse(acc, [{:raw, picture}]), trailer}
    end
  end

  defp video_start(data) do
    case :binary.match(data, for(size <- 8..64, do: <<size::32, "ftyp">>)) do
      {at, _} -> at
      :nomatch -> byte_size(data)
    end
  end

  # Tables and the starts of further scans are skipped as wholes, since the
  # bytes in them may look like markers.
  defp next_segment(data, from) do
    case :binary.match(data, <<0xFF>>, scope: {from, byte_size(data) - from}) do
      {at, 1} when at + 1 < byte_size(data) ->
        case next(:binary.at(data, at + 1), at, segment_stop(data, at)) do
          from when is_integer(from) -> next_segment(data, from)
          found -> found
        end

      _none ->
        :none
    end
  end

  # What is at an FF, or where to go on.
  defp next(0xD9, at, _stop), do: {:end, at}
  defp next(0xFF, at, _stop), do: at + 1
  defp next(_marker, at, nil), do: at + 2

  defp next(marker, at, stop) when marker in 0xE0..0xEF or marker == 0xFE,
    do: {:metadata, marker, at, stop}

  defp next(_table_or_scan, _at, stop), do: stop

  # How the metadata cameras and editors write starts. No damage looks like it.
  @metadata ["Exif\0", "http://ns.adobe.com/", "Photoshop 3.0\0", "MPF\0"]

  # Where a segment ends, or nil when there is none: a damaged byte of the
  # picture can look like the start of one. A real one is followed by another,
  # the start of a scan by its data.
  defp segment_stop(data, at) do
    with <<0xFF, marker, size::16>>
         when size >= 2 and marker >= 0xC0 and marker not in 0xD0..0xD9 <- slice(data, at, 4),
         stop = at + 2 + size,
         true <- scan?(marker, size, data, at) or marker_at?(data, stop) or metadata?(data, at) do
      min(stop, byte_size(data))
    else
      _ -> nil
    end
  end

  # The start of a scan of one to four colors.
  defp scan?(0xDA, size, data, at) do
    case slice(data, at + 4, 1) do
      <<colors>> when colors in 1..4 -> size == 6 + 2 * colors
      _ -> false
    end
  end

  defp scan?(_marker, _size, _data, _at), do: false

  defp marker_at?(data, at) do
    case slice(data, at, 2) do
      <<0xFF, marker>> -> marker >= 0xC0 or marker == 0x01
      _ -> false
    end
  end

  defp metadata?(data, at) do
    start = binary_part(data, at + 4, min(29, byte_size(data) - at - 4))
    :binary.at(data, at + 1) in 0xE0..0xEF and String.starts_with?(start, @metadata)
  end

  defp slice(data, at, size) when at + size <= byte_size(data), do: binary_part(data, at, size)
  defp slice(_data, _at, _size), do: <<>>

  defp edit(segments, context) do
    {edited, _exif?} = Enum.map_reduce(segments, false, &edit_segment(&1, &2, context))
    edited
  end

  defp edit_segment({:raw, bytes}, exif?, _context), do: {bytes, exif?}

  # Readers use the first EXIF; another one is left over from an editor.
  defp edit_segment({0xE1, "Exif\0\0" <> _}, true, _context), do: {[], true}

  defp edit_segment({0xE1, <<"Exif\0", pad, tiff::binary>>}, _exif?, context) do
    tiff = FileMetadata.exif(tiff, context.parts)
    {if(tiff, do: segment(0xE1, [<<"Exif\0", pad>>, tiff]), else: []), true}
  end

  # Its thumbnail may show what was cropped away.
  defp edit_segment({0xE0, <<"JFIF\0", density::binary-size(7), _::binary>>}, exif?, %{
         metadata?: true
       }),
       do: {segment(0xE0, <<"JFIF\0", density::binary, 0, 0>>), exif?}

  defp edit_segment({marker, payload}, exif?, %{metadata?: true}),
    do: {if(picture?(marker, payload), do: segment(marker, payload), else: []), exif?}

  defp edit_segment({0xE1, @xmp <> xmp}, exif?, %{parts: parts}) do
    xmp = if :gps in parts, do: FileMetadata.xmp_without_gps(xmp), else: xmp
    {if(xmp, do: segment(0xE1, [@xmp, xmp]), else: []), exif?}
  end

  defp edit_segment({0xE1, @xmp_extension <> _}, exif?, %{gps?: true, extension_gps?: true}),
    do: {[], exif?}

  defp edit_segment({0xEB, _credentials}, exif?, %{gps?: true, credentials_gps?: true}),
    do: {[], exif?}

  defp edit_segment({marker, payload}, exif?, context) do
    gone? = context.gps? and not picture?(marker, payload) and FileMetadata.gps_data?(payload)
    {if(gone?, do: [], else: segment(marker, payload)), exif?}
  end

  # The segments that change how the picture looks.
  defp picture?(marker, _payload) when marker not in 0xE0..0xEF and marker != 0xFE, do: true
  defp picture?(0xE0, "JFIF\0" <> _), do: true
  defp picture?(0xE2, "ICC_PROFILE\0" <> _), do: true
  defp picture?(0xEE, "Adobe" <> _), do: true
  defp picture?(_marker, _payload), do: false

  defp segment(marker, payload),
    do: [<<0xFF, marker, IO.iodata_length(payload) + 2::16>>, payload]

  # Content credentials may repeat the EXIF, and go on in several segments.
  defp credentials_gps?(segments) do
    text = for {0xEB, payload} <- segments, into: <<>>, do: payload
    FileMetadata.gps_data?(text)
  end

  # The position may be cut in two between segments, so they are read as one.
  defp extension_gps?(segments) do
    text =
      for {0xE1, <<@xmp_extension, _::binary>> = payload} <- segments,
          byte_size(payload) >= @extension_header,
          into: <<>>,
          do: binary_part(payload, @extension_header, byte_size(payload) - @extension_header)

    FileMetadata.gps?(text)
  end

  # Without the metadata that describes it, what follows the picture can't be
  # used. Else the further images are cleaned too, and a video, which has a
  # position of its own, goes.
  defp trailer(_trailer, %{metadata?: true}), do: []

  defp trailer(trailer, context) do
    space = zeros(trailer, 0)
    <<zeros::binary-size(^space), rest::binary>> = trailer

    case further_image(rest, context) do
      [] -> []
      image -> [zeros | image]
    end
  end

  # Space before the next image.
  defp zeros(<<0, rest::binary>>, count), do: zeros(rest, count + 1)
  defp zeros(_rest, count), do: count

  defp further_image(<<0xFF, 0xD8, 0xFF, _::binary>> = image, %{parts: parts, images: left})
       when left > 0 do
    case strip(image, parts, left) do
      {:ok, stripped} -> stripped
      {:error, _} -> []
    end
  end

  defp further_image(_other, _context), do: []
end
