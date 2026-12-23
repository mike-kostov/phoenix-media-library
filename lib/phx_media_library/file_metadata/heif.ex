defmodule PhxMediaLibrary.FileMetadata.Heif do
  @moduledoc false
  # AVIF and HEIC files are boxes in boxes. The "meta" box lists the items of
  # the file (iinf), the picture and its EXIF and XMP alike, and where the bytes
  # of each are (iloc). Those are positions in the file, so what is removed is
  # overwritten and everything stays where it is, but for what is at the end.

  alias PhxMediaLibrary.FileMetadata
  alias PhxMediaLibrary.FileMetadata.{Exif, Hdr}

  # What a picture can be made of, in the file and in its "meta" box. Others are
  # the video of a motion photo (mpvd), a phone maker's data (sefd), content
  # credentials (uuid), and what an editor left in the free space.
  @picture ~w(ftyp meta mdat moov idat pdin)
  @meta ~w(hdlr pitm iinf iloc iref iprp idat dinf ipro grpl)

  # Kinds that may hold anything, so `:gps` looks into them.
  @containers ~w(uuid free skip)

  # A title, a description and tags, among the properties of the picture.
  @texts ~w(udes altt)

  @max_parts FileMetadata.max_parts()

  @brands ~w(avif avis heic heix heim heis hevc hevx mif1 msf1)

  @doc "Whether an ftyp box names one of these formats."
  @spec brand?(binary()) :: boolean()
  def brand?(<<major::binary-size(4), _version::32, compatible::binary>>),
    do:
      Enum.any?(
        [major | for(<<brand::binary-size(4) <- compatible>>, do: brand)],
        &(&1 in @brands)
      )

  def brand?(_ftyp), do: false

  @spec strip(binary(), [FileMetadata.part()]) :: {:ok, iodata()} | {:error, :malformed}
  def strip(content, parts) do
    boxes = boxes(content, 0, byte_size(content))

    case List.keyfind(boxes, "meta", 0) do
      nil -> {:error, :malformed}
      meta -> {:ok, strip(content, parts, boxes, meta)}
    end
  end

  defp strip(content, parts, boxes, meta) do
    extras = extras(content, boxes, parts)
    kept = kept_size(boxes, extras, byte_size(content))
    {_, at, size, _} = meta
    in_meta = boxes(content, at + 4, at + size)
    items = items(content, in_meta)
    apart!(items, extras)

    apple? =
      Enum.any?(
        items,
        &(elem(&1, 0) == :xmp and Hdr.apple?(edited(:xmp, read(content, &1), parts)))
      )

    edits =
      Enum.flat_map(items, &edits(content, &1, parts, apple?)) ++
        Enum.flat_map(
          extras ++ unknown(content, in_meta, @meta, parts) ++ in_movie(content, boxes),
          &free/1
        ) ++ texts(content, in_meta, parts)

    edit(content, Enum.reject(edits, fn {at, _new} -> at >= kept end), kept)
  end

  # All edits at once, as a file can have thousands of items.
  defp edit(content, edits, kept) do
    {edited, stop} =
      edits
      |> Enum.sort()
      |> Enum.map_reduce(0, fn
        {at, _new}, stop when at < stop -> raise ArgumentError, "metadata that shares bytes"
        {at, new}, stop -> {[binary_part(content, stop, at - stop), new], at + byte_size(new)}
      end)

    if stop > kept, do: raise(ArgumentError, "metadata that shares bytes with what goes")
    [edited, binary_part(content, stop, kept - stop)]
  end

  # {type, position and size of the content, position} of each box in this
  # range.
  defp boxes(content, at, stop, left \\ @max_parts)
  defp boxes(_content, at, stop, _left) when at + 8 > stop, do: []

  defp boxes(content, at, stop, left) do
    if left == 0, do: raise(ArgumentError, "too many boxes")

    {header, size, type} =
      case binary_part(content, at, min(16, stop - at)) do
        <<1::32, type::binary-size(4), size::64>> -> {16, size, type}
        <<0::32, type::binary-size(4), _::binary>> -> {8, stop - at, type}
        <<size::32, type::binary-size(4), _::binary>> -> {8, size, type}
      end

    if size < header or at + size > stop, do: raise(ArgumentError, "a box past the end")
    [{type, at + header, size - header, at} | boxes(content, at + size, stop, left - 1)]
  end

  defp children(_content, nil), do: []
  defp children(content, {_type, at, size, _start}), do: boxes(content, at, at + size)

  # -- Boxes that aren't the picture -----------------------------------------

  # A second file after the picture is the video of a motion photo.
  defp extras(content, [first | rest], parts) do
    {picture, video} = Enum.split_while(rest, &(elem(&1, 0) != "ftyp"))
    # Readers use the first "meta".
    others = picture |> Enum.filter(&(elem(&1, 0) == "meta")) |> Enum.drop(1)
    unknown(content, [first | picture], @picture, parts) ++ others ++ video
  end

  defp unknown(content, boxes, known, parts) do
    Enum.filter(boxes, fn {type, at, size, _start} ->
      cond do
        type in known -> false
        :editor_meta in parts or type not in @containers -> true
        :gps in parts -> FileMetadata.gps_data?(binary_part(content, at, size))
        true -> false
      end
    end)
  end

  # How much of the file is left without the extras at its end.
  defp kept_size(boxes, extras, size) do
    boxes
    |> Enum.reverse()
    |> Enum.zip(Enum.sort_by(extras, &elem(&1, 3), :desc))
    |> Enum.take_while(fn {box, extra} -> box == extra end)
    |> Enum.reduce(size, fn {{_, _, _, start}, _}, _size -> start end)
  end

  # An image sequence is a video, with the same places for a position.
  defp in_movie(content, boxes) do
    moov = children(content, List.keyfind(boxes, "moov", 0))
    metadata(moov) ++ Enum.flat_map(moov, &in_track(content, &1))
  end

  defp in_track(content, {"trak", _, _, _} = track) do
    boxes = children(content, track)
    pictures!(content, boxes)
    metadata(boxes)
  end

  defp in_track(_content, _box), do: []

  defp metadata(boxes), do: Enum.filter(boxes, &(elem(&1, 0) in ~w(udta meta)))

  # A track can also be a list of positions.
  defp pictures!(content, track) do
    media = children(content, List.keyfind(track, "mdia", 0))
    {_, at, _, _} = List.keyfind(media, "hdlr", 0)

    if binary_part(content, at + 8, 4) not in ~w(pict vide auxv),
      do: raise(ArgumentError, "a track that isn't pictures")
  end

  # Readers skip a box of the type "free".
  defp free({_type, at, size, start}), do: [{start + 4, "free"}, {at, zeros(size)}]

  # Emptied and not freed, as the properties are found by their number.
  defp texts(content, meta, parts) do
    properties = children(content, List.keyfind(meta, "iprp", 0))

    for {type, at, size, _} when type in @texts <-
          children(content, List.keyfind(properties, "ipco", 0)),
        :editor_meta in parts or
          (:gps in parts and FileMetadata.gps?(binary_part(content, at, size))),
        do: {at, zeros(size)}
  end

  # -- Items -----------------------------------------------------------------

  # {kind, extents} of each item; an extent is {position, size}. The kind is
  # `:exif`, `:xmp`, `:other` for other data, and nil for a picture.
  defp items(content, meta) do
    kinds = kinds(content, List.keyfind(meta, "iinf", 0))

    idat =
      case List.keyfind(meta, "idat", 0) do
        {_, at, _size, _} -> at
        nil -> nil
      end

    # A picture may be made of other items; metadata may not.
    for {id, method, extents} <- locations(content, List.keyfind(meta, "iloc", 0)),
        method == 0 or is_map_key(kinds, id),
        do: {kinds[id], places(extents, kinds[id], base(method, idat))}
  end

  # From the start of the file, or of the "idat" box.
  defp base(0, _idat), do: 0
  defp base(1, idat) when is_integer(idat), do: idat
  defp base(_method, _idat), do: raise(ArgumentError, "an item within an item")

  defp places(extents, kind, base) do
    # No size means all of the file.
    if kind != nil and List.keymember?(extents, 0, 1),
      do: raise(ArgumentError, "an item without a size")

    for {position, size} <- extents, do: {base + position, size}
  end

  defp kinds(_content, nil), do: %{}

  defp kinds(content, {_, at, size, _}) do
    # A version 0 list counts in 16 bits.
    header = if :binary.at(content, at) == 0, do: 6, else: 8

    for {"infe", at, size, _} <- boxes(content, at + header, at + size),
        {id, kind} <- kind(binary_part(content, at, size)),
        into: %{},
        do: {id, kind}
  end

  defp kind(<<2, _flags::24, id::16, _protection::16, type::binary-size(4), rest::binary>>),
    do: kind(id, type, rest)

  defp kind(<<3, _flags::24, id::32, _protection::16, type::binary-size(4), rest::binary>>),
    do: kind(id, type, rest)

  defp kind(_older), do: raise(ArgumentError, "an item without a type")

  defp kind(id, "Exif", _rest), do: [{id, :exif}]

  defp kind(id, "mime", rest) do
    [_name, rest] = :binary.split(rest, <<0>>)
    [type | _] = :binary.split(rest, <<0>>)
    [{id, if(type == "application/rdf+xml", do: :xmp, else: :other)}]
  end

  defp kind(id, "uri ", _rest), do: [{id, :other}]

  defp kind(_id, _type, _rest), do: []

  defp locations(_content, nil), do: []

  defp locations(content, {_, at, size, _}) do
    <<version, _flags::24, offset_size::4, length_size::4, base_size::4, index_size::4,
      rest::binary>> = binary_part(content, at, size)

    id_size = if version < 2, do: 16, else: 32
    index_size = if version == 0, do: 0, else: index_size
    if offset_size + length_size == 0, do: raise(ArgumentError, "items without a place")
    <<count::size(^id_size), rest::binary>> = rest
    sizes = {id_size, offset_size * 8, length_size * 8, base_size * 8, index_size * 8}

    {locations, _} =
      Enum.map_reduce(1..count//1, {rest, @max_parts}, &location(&1, &2, version, sizes))

    locations
  end

  # With how many more extents the file may have.
  defp location(_nth, {rest, left}, version, sizes) do
    {id_size, offset_size, length_size, base_size, index_size} = sizes
    <<id::size(^id_size), rest::binary>> = rest

    {method, rest} =
      if version == 0 do
        {0, rest}
      else
        <<_reserved::12, method::4, rest::binary>> = rest
        {method, rest}
      end

    <<_reference::16, base::size(^base_size), count::16, rest::binary>> = rest
    left = left - 1 - count
    if left < 0, do: raise(ArgumentError, "too many extents")

    {extents, rest} =
      Enum.map_reduce(1..count//1, rest, fn _nth, rest ->
        <<_index::size(^index_size), offset::size(^offset_size), length::size(^length_size),
          rest::binary>> = rest

        {{base + offset, length}, rest}
      end)

    {{id, method, extents}, {rest, left}}
  end

  # Metadata that shares bytes with something else can't be cleaned alone, and
  # items that share them with each other would each be read in full.
  defp apart!(items, extras) do
    metadata =
      for {kind, extents} when kind != nil <- items, {at, size} <- extents, do: {at, size}

    pictures = for {nil, extents} <- items, {at, size} when size > 0 <- extents, do: {at, size}
    extras = for {_type, at, size, _start} <- extras, do: {at, size}

    if overlap?(metadata) or shared?(pictures, metadata ++ extras),
      do: raise(ArgumentError, "items that share bytes")
  end

  defp overlap?(ranges) do
    ranges = Enum.sort(ranges)

    ranges
    |> Enum.zip(Enum.drop(ranges, 1))
    |> Enum.any?(fn {{at, size}, {next, _}} -> at + size > next end)
  end

  # Whether a range of the one list has bytes of the other. Pictures may share
  # bytes among themselves.
  defp shared?(pictures, others) do
    shared_sorted?(joined(pictures), Enum.sort(others))
  end

  defp shared_sorted?([{at, size} | rest] = ranges, [{other, other_size} | others] = all) do
    cond do
      at + size <= other -> shared_sorted?(rest, all)
      other + other_size <= at -> shared_sorted?(ranges, others)
      true -> true
    end
  end

  defp shared_sorted?(_ranges, _others), do: false

  # The same bytes as ranges in order, that don't overlap.
  defp joined(ranges) do
    ranges
    |> Enum.sort()
    |> Enum.reduce([], fn
      {at, size}, [{last, last_size} | rest] when at <= last + last_size ->
        [{last, max(last_size, at + size - last)} | rest]

      range, acc ->
        [range | acc]
    end)
    |> Enum.reverse()
  end

  # {position, new bytes} for each extent of an item.
  defp edits(_content, {nil, _extents}, _parts, _apple?), do: []

  defp edits(content, {kind, extents} = item, parts, apple?) do
    edited =
      if kind == :exif,
        do: edited_exif(read(content, item), parts, apple?),
        else: edited(kind, read(content, item), parts)

    {edits, <<>>} =
      Enum.map_reduce(extents, edited, fn {at, size}, new ->
        <<part::binary-size(^size), new::binary>> = new
        {{at, part}, new}
      end)

    edits
  end

  defp read(content, {_kind, extents}),
    do: for({at, size} <- extents, into: <<>>, do: binary_part(content, at, size))

  # The EXIF starts after a number that says how far in. Without room for all
  # that should stay, how the photo is turned does.
  defp edited_exif(<<skip::32, start::binary-size(skip), tiff::binary>> = old, parts, apple?) do
    start = if :exif in parts and start != "Exif\0\0", do: "", else: start
    exif = FileMetadata.exif(tiff, parts, apple?)

    [exif, Exif.orientation_only(tiff), Exif.with_orientation(1)]
    |> Enum.filter(&(&1 && 4 + byte_size(start) + byte_size(&1) <= byte_size(old)))
    |> case do
      [exif | _] -> fill(<<byte_size(start)::32, start::binary, exif::binary>>, byte_size(old), 0)
      [] -> zeros(byte_size(old))
    end
  end

  defp edited(:xmp, old, parts) do
    cond do
      :editor_meta in parts -> hdr_xmp(old)
      :gps in parts -> FileMetadata.xmp_without_gps(old) || hdr_xmp(old)
      true -> old
    end
  end

  defp edited(:other, old, parts) do
    if :editor_meta in parts or (:gps in parts and FileMetadata.gps_data?(old)),
      do: fill("", byte_size(old), ?\s),
      else: old
  end

  # The element around it is optional, and may have been left out.
  defp hdr_xmp(old) do
    hdr = Hdr.xmp(old, nil, :short) || ""
    short = String.replace(hdr, ~r/<\/?x:xmpmeta[^>]*>/, "")
    fits = Enum.find([hdr, short, ""], &(byte_size(&1) <= byte_size(old)))
    fill(fits, byte_size(old), ?\s)
  end

  defp zeros(size), do: :binary.copy(<<0>>, size)

  defp fill(content, size, _byte) when byte_size(content) > size, do: zeros(size)

  defp fill(content, size, byte),
    do: content <> :binary.copy(<<byte>>, size - byte_size(content))
end
