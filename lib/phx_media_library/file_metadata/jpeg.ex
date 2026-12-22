defmodule PhxMediaLibrary.FileMetadata.Jpeg do
  @moduledoc false
  # A JPEG is a list of segments (tables, metadata), then the picture. Phones
  # append further images after it: an HDR gain map, a preview, or the video
  # of a motion photo, each with metadata of its own.

  alias PhxMediaLibrary.FileMetadata
  alias PhxMediaLibrary.FileMetadata.Hdr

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
  def strip(<<0xFF, 0xD8, rest::binary>> = content, parts) do
    with {:ok, segments, trailer} <- segments(rest, [], @max_parts) do
      images = images(trailer, byte_size(content) - byte_size(trailer), @max_images)
      images = if :editor_meta in parts, do: gain_map(images), else: images
      images = Enum.map(images, &Map.put(&1, :content, clean(&1.segments, parts)))
      gain_map = Enum.find(images, &gain_map?/1)

      picture =
        edit(segments, parts, %{
          index?: images != [] or :editor_meta not in parts,
          gain_map?: images != [],
          gain_map_size: if(gain_map, do: byte_size(gain_map.content)),
          sizes: for(i <- images, byte_size(i.content) < i.size, into: %{}, do: sizes(i)),
          apple?: Enum.any?(images, &Hdr.apple?(xmp_numbers(&1)))
        })

      {:ok, join(picture, images, content, parts)}
    end
  end

  defp clean(segments, parts),
    do: IO.iodata_to_binary([<<0xFF, 0xD8>>, edit(segments, parts, %{gain_map?: true})])

  defp sizes(image), do: {"#{image.size}", "#{byte_size(image.content)}"}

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
        picture = binary_part(data, 0, at - filling(data, at, 0))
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

  # The FF before a marker, which would become part of what follows it.
  defp filling(data, at, count) do
    if at > count and :binary.at(data, at - count - 1) == 0xFF,
      do: filling(data, at, count + 1),
      else: count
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

  # The segments without `parts`; with `index?`, {:index, payload} is left to
  # join/4. `more` says what is known of the images that follow.
  defp edit(segments, parts, more) do
    context =
      Map.merge(
        %{
          parts: parts,
          editor_meta?: :editor_meta in parts,
          gps?: :gps in parts,
          extension_gps?: extension_gps?(segments),
          photoshop_exif?: photoshop_exif?(segments),
          credentials_gps?: credentials_gps?(segments),
          index?: false,
          gain_map?: false,
          gain_map_size: nil,
          sizes: %{},
          apple?: false
        },
        more
      )

    {edited, _seen} = Enum.map_reduce(segments, [], &edit_segment(&1, &2, context))
    edited
  end

  # Of EXIF, and of the numbers for a gain map, readers use the first. `seen`
  # has the kinds there were.
  defp edit_segment({:raw, bytes}, seen, _context), do: {bytes, seen}

  defp edit_segment({0xE1, <<"Exif\0", pad, tiff::binary>>}, seen, context) do
    tiff = if :exif not in seen, do: FileMetadata.exif(tiff, context.parts, context.apple?)
    {if(tiff, do: segment(0xE1, [<<"Exif\0", pad>>, tiff]), else: []), [:exif | seen]}
  end

  # Its thumbnail may show what was cropped away.
  defp edit_segment({0xE0, <<"JFIF\0", density::binary-size(7), _::binary>>}, seen, %{
         editor_meta?: true
       }),
       do: {segment(0xE0, <<"JFIF\0", density::binary, 0, 0>>), seen}

  defp edit_segment({0xE2, "MPF\0" <> _ = index}, seen, %{index?: true}),
    do: {{:index, index}, seen}

  defp edit_segment({0xE1, @xmp <> xmp}, seen, %{editor_meta?: true, gain_map?: true} = context) do
    numbers = if :xmp not in seen, do: Hdr.xmp(xmp, context.gain_map_size)
    if numbers, do: {segment(0xE1, [@xmp, numbers]), [:xmp | seen]}, else: {[], seen}
  end

  defp edit_segment({marker, payload}, seen, %{editor_meta?: true} = context) do
    numbers = if marker == 0xE2 and context.gain_map? and :iso not in seen, do: Hdr.iso(payload)

    cond do
      numbers -> {segment(0xE2, numbers), [:iso | seen]}
      picture?(marker, payload) -> {segment(marker, payload), seen}
      true -> {[], seen}
    end
  end

  defp edit_segment({0xE1, @xmp <> xmp}, seen, context) do
    xmp = with_sizes(xmp, context.sizes)

    without =
      cond do
        not context.gps? -> xmp
        # Readers use the first.
        :xmp in seen and FileMetadata.gps?(xmp) -> nil
        # Without all of it, an HDR photo still needs its numbers.
        true -> FileMetadata.xmp_without_gps(xmp) || Hdr.xmp(xmp, context.gain_map_size)
      end

    {if(without, do: segment(0xE1, [@xmp, without]), else: []), [:xmp | seen]}
  end

  # The IPTC next to the EXIF goes too.
  defp edit_segment({0xED, _photoshop}, seen, %{photoshop_exif?: true}), do: {[], seen}

  defp edit_segment({0xE1, @xmp_extension <> _}, seen, %{gps?: true, extension_gps?: true}),
    do: {[], seen}

  defp edit_segment({0xEB, _credentials}, seen, %{gps?: true, credentials_gps?: true}),
    do: {[], seen}

  defp edit_segment({marker, payload}, seen, context) do
    gone? =
      context.gps? and not picture?(marker, payload) and FileMetadata.gps_data?(payload)

    {if(gone?, do: [], else: segment(marker, payload)), seen}
  end

  # Google's XMP in the picture says how long each image after it is. Images
  # only get smaller, so the numbers don't get longer.
  defp with_sizes(xmp, sizes) when sizes == %{}, do: xmp

  defp with_sizes(xmp, sizes) do
    Regex.replace(~r/(Item:Length(?:\s{0,9}=\s{0,9}["']|>))(\d{1,10})\b/, xmp, fn _, name, size ->
      name <> Map.get(sizes, size, size)
    end)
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

  # Photoshop's blocks can hold EXIF, and also go on in the next segment.
  defp photoshop_exif?(segments) do
    blocks = for {0xED, "Photoshop 3.0\0" <> blocks} <- segments, into: <<>>, do: blocks
    FileMetadata.exif_data?(blocks)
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

  # -- What follows the picture ------------------------------------------------

  # The further images, up to something else, which is dropped: a video has a
  # position of its own.
  defp images(_trailer, _at, 0), do: []

  defp images(trailer, at, left) do
    space = zeros(trailer, 0)
    <<zeros::binary-size(^space), image::binary>> = trailer

    with <<0xFF, 0xD8, 0xFF, _::binary>> <- image,
         <<_::16, rest::binary>> = image,
         {:ok, segments, trailer} <- segments(rest, [], @max_parts_of_these) do
      size = byte_size(image) - byte_size(trailer)

      [
        %{at: at + space, size: size, space: zeros, segments: segments}
        | images(trailer, at + space + size, left - 1)
      ]
    else
      _ -> []
    end
  end

  # Space before the next image.
  defp zeros(<<0, rest::binary>>, count), do: zeros(rest, count + 1)
  defp zeros(_rest, count), do: count

  # The one that makes it an HDR photo. A preview can show what an editor cut
  # off or painted over.
  defp gain_map(images) do
    case Enum.find(images, &gain_map?/1) do
      nil -> []
      image -> [%{image | space: <<>>}]
    end
  end

  defp gain_map?(image) do
    iso = Enum.find_value(image.segments, &(elem(&1, 0) == 0xE2 and Hdr.iso(elem(&1, 1))))
    Hdr.gain_map?(xmp_numbers(image)) or Hdr.gain_map?(iso || nil)
  end

  defp xmp_numbers(image) do
    Enum.find_value(image.segments, fn
      {0xE1, @xmp <> xmp} -> Hdr.xmp(xmp)
      _ -> nil
    end)
  end

  # The picture and its further images, with an index of where they are now.
  defp join(picture, images, content, parts) do
    images_content = Enum.map(images, &[&1.space, &1.content])

    case Enum.split_while(picture, &(not match?({:index, _}, &1))) do
      {_, []} ->
        [<<0xFF, 0xD8>>, picture, images_content]

      {before, [{:index, index} | rest]} ->
        rest = Enum.reject(rest, &match?({:index, _}, &1))
        index = index(index, before, rest, images, content, :editor_meta in parts)
        [<<0xFF, 0xD8>>, before, index, rest, images_content]
    end
  end

  # Made again when something moved or was dropped, and with :editor_meta, as it
  # can have more, such as an id for each image.
  defp index(index, before, rest, images, content, renew?) do
    at = 2 + IO.iodata_length(before)
    after_it = at + IO.iodata_length(rest)
    old = IO.iodata_to_binary(segment(0xE2, index))
    {old_at, _} = :binary.match(content, old)
    entries = Hdr.read_index(index, old_at)

    here? = fn {_, at, _} -> at == 0 or Enum.any?(images, &(&1.at == at)) end

    same? =
      placed(images, after_it + byte_size(old)) == Enum.map(images, &{&1.at, &1.size}) and
        Enum.all?(entries, here?)

    if same? and not renew? do
      old
    else
      size = after_it + Hdr.index_size(length(images) + 1)

      places =
        for {image, {position, size}} <- Enum.zip(images, placed(images, size)),
            do: {attributes(entries, image.at, 0), position, size}

      # 03 is the type of a main picture.
      segment(0xE2, Hdr.index([{attributes(entries, 0, 0x030000), 0, size} | places], at))
    end
  end

  defp attributes(entries, position, default) do
    case List.keyfind(entries, position, 1) do
      {attributes, _, _} -> attributes
      nil -> default
    end
  end

  # {position, size} of each image after a picture of this size.
  defp placed(images, picture_size) do
    {places, _end} =
      Enum.map_reduce(images, picture_size, fn image, at ->
        at = at + byte_size(image.space)
        {{at, byte_size(image.content)}, at + byte_size(image.content)}
      end)

    places
  end
end
