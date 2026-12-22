defmodule PhxMediaLibrary.FileMetadata.Exif do
  @moduledoc false
  # EXIF is a small TIFF file: a header, then a table of entries, some of
  # which point to further tables, such as the one with the GPS position. The
  # entries hold offsets, so every other byte is kept where it is.

  alias PhxMediaLibrary.FileMetadata

  @orientation 0x0112
  @gps 0x8825
  @exif_table 0x8769
  @maker_note 0x927C
  @apple "Apple iOS\0"
  # XMP, IPTC and Photoshop's blocks.
  @editors [0x02BC, 0x83BB, 0x8649]

  # Bytes per value, by TIFF type.
  @sizes %{
    1 => 1,
    2 => 1,
    3 => 2,
    4 => 4,
    5 => 8,
    6 => 1,
    7 => 1,
    8 => 2,
    9 => 4,
    10 => 8,
    11 => 4,
    12 => 8
  }

  @doc """
  EXIF that says only how the photo is turned, or `nil` when it isn't.
  """
  @spec orientation_only(binary()) :: binary() | nil
  def orientation_only(tiff) do
    case orientation(tiff) do
      turned when turned in 2..8 -> with_orientation(turned)
      _ -> nil
    end
  end

  @doc """
  EXIF that says only how the photo is turned, and how bright an iPhone meant
  its HDR photo to be: two numbers of the maker note, without which Apple's
  software shows it without HDR. `nil` when there is neither.
  """
  @spec orientation_and_headroom(binary()) :: binary() | nil
  def orientation_and_headroom(tiff) do
    case headroom(tiff) do
      nil ->
        orientation_only(tiff)

      values ->
        # A table with these two at 14, and their values after it, at 44.
        table =
          for {{tag, _}, nth} <- Enum.with_index(values),
              into: <<>>,
              do: <<tag::16, 10::16, 1::32, 44 + 8 * nth::32>>

        numbers = for {_tag, value} <- values, into: <<>>, do: value
        note = <<@apple, 1::16, "MM", 2::16, table::binary, 0::32, numbers::binary>>

        <<"MM", 42::16, 8::32, 2::16, @orientation::16, 3::16, 1::32, orientation(tiff) || 1::16,
          0::16, @exif_table::16, 4::16, 1::32, 38::32, 0::32, 1::16, @maker_note::16, 7::16,
          byte_size(note)::32, 56::32, 0::32, note::binary>>
    end
  end

  # The two numbers Apple's documentation computes the headroom from.
  @headroom [0x21, 0x30]

  defp headroom(tiff) do
    {endian, at} = header(tiff)

    with {_, _, _, _, pointer} <- List.keyfind(entries(tiff, endian, at), @exif_table, 1),
         {_, _, _, _, _} = entry <-
           List.keyfind(entries(tiff, endian, int(pointer, endian)), @maker_note, 1),
         <<@apple, _version::16, "MM", _::binary>> = note <- value(tiff, entry, endian),
         entries = entries(note, :big, 14),
         [_, _] = values <-
           for(
             tag <- @headroom,
             {_, _, 10, 1, <<at::32>>} <- [List.keyfind(entries, tag, 1)],
             do: {tag, binary_part(note, at, 8)}
           ) do
      values
    else
      _ -> nil
    end
  rescue
    _ in [ArgumentError, FunctionClauseError] -> nil
  end

  @doc "EXIF that says only this orientation, 26 bytes."
  @spec with_orientation(1..8) :: binary()
  def with_orientation(value),
    do: <<"MM", 42::16, 8::32, 1::16, @orientation::16, 3::16, 1::32, value::16, 0::16, 0::32>>

  @doc "The orientation, 1 to 8, or `nil`."
  @spec orientation(binary()) :: 1..8 | nil
  def orientation(tiff) do
    {endian, at} = header(tiff)

    # Some writers use four bytes for it, and readers accept that.
    value =
      case List.keyfind(entries(tiff, endian, at), @orientation, 1) do
        {_, _, type, _, <<value::binary-size(2), _::16>>} when type in [3, 8] -> value
        {_, _, type, _, value} when type in [4, 9] -> value
        _ -> <<0>>
      end

    case int(value, endian) do
      turned when turned in 1..8 -> turned
      _ -> nil
    end
  rescue
    _ in [ArgumentError, FunctionClauseError] -> nil
  end

  @doc """
  EXIF of the same length without the GPS table and the values it points to
  (`:gps`), and without the XMP, IPTC and Photoshop blocks some editors put
  into it (`:editor_meta`). When its structure can't be followed, only the
  orientation is left, if any.
  """
  @spec without(binary(), [FileMetadata.part()]) :: binary() | nil
  def without(tiff, parts) do
    {endian, at} = header(tiff)

    # From the end, as the entries after a removed one move up.
    tiff
    |> entries(endian, at)
    |> Enum.filter(&remove?(&1, tiff, endian, parts))
    |> Enum.reverse()
    |> remove(tiff, endian, at)
  rescue
    _ in [ArgumentError, FunctionClauseError] -> orientation_only(tiff)
  end

  defp remove([], tiff, _endian, _at), do: tiff

  # Each is there once, or it isn't EXIF.
  defp remove(entries, _tiff, _endian, _at) when length(entries) > 4,
    do: raise(ArgumentError, "a table with the same tag many times")

  defp remove(entries, tiff, endian, at) do
    count = length(entries(tiff, endian, at))
    ranges = Enum.flat_map(entries, &content(tiff, &1, endian))

    if Enum.any?(ranges, &(overlap?(&1, {0, 8}) or overlap?(&1, {at, 2 + 12 * count + 4}))),
      do: raise(ArgumentError, "a value within the table")

    {tiff, _count} =
      Enum.reduce(entries, {Enum.reduce(ranges, tiff, &blank/2), count}, fn
        {position, _, _, _, _}, {tiff, count} ->
          {remove_entry(tiff, endian, at, count, position), count - 1}
      end)

    tiff
  end

  defp overlap?({at, size}, {other, other_size}),
    do: at < other + other_size and other < at + size

  defp remove?({_, @gps, _, _, _}, _tiff, _endian, parts), do: :gps in parts

  defp remove?({_, tag, _, _, _} = entry, tiff, endian, parts) when tag in @editors,
    do: :editor_meta in parts or (:gps in parts and position?(value(tiff, entry, endian)))

  defp remove?(_entry, _tiff, _endian, _parts), do: false

  defp position?(value), do: FileMetadata.gps?(value) or FileMetadata.gps_data?(value)

  # {position, size} of all that an entry points to.
  defp content(tiff, {_, @gps, _, _, pointer}, endian) do
    at = int(pointer, endian)
    gps = entries(tiff, endian, at)
    ranges = Enum.flat_map(gps, &pointed(&1, endian))

    # It has 32 tags, all short.
    if length(gps) > 64 or ranges |> Enum.map(&elem(&1, 1)) |> Enum.sum() > 65_536,
      do: raise(ArgumentError, "not a table of GPS tags")

    [{at, 2 + 12 * length(gps)} | ranges]
  end

  defp content(_tiff, entry, endian), do: pointed(entry, endian)

  # Values of up to four bytes are in the entry itself.
  defp pointed({_, _, _, _, value} = entry, endian) do
    size = size(entry)
    if size > 4, do: [{int(value, endian), size}], else: []
  end

  defp value(tiff, {_, _, _, _, value} = entry, endian) do
    case pointed(entry, endian) do
      [{at, size}] -> binary_part(tiff, at, size)
      [] -> value
    end
  end

  defp size({_position, _tag, type, count, _value}), do: Map.get(@sizes, type, 1) * count

  # The entries after it move up, with the offset of the next table.
  defp remove_entry(tiff, endian, at, count, position) do
    table_end = min(at + 2 + 12 * count + 4, byte_size(tiff))
    following = binary_part(tiff, position + 12, table_end - position - 12)

    tiff
    |> put(at, encode(count - 1, endian))
    |> put(position, following <> <<0::96>>)
  end

  defp header(<<"II", 42::16-little, at::32-little, _::binary>>), do: {:little, at}
  defp header(<<"MM", 42::16-big, at::32-big, _::binary>>), do: {:big, at}

  # {position, tag, type, count, value or offset} of each entry in the table.
  # Readers use what is there of a table that says it is longer.
  defp entries(tiff, endian, at) do
    count = tiff |> binary_part(at, 2) |> int(endian) |> min(div(byte_size(tiff) - at - 2, 12))

    for i <- 0..(count - 1)//1, position = at + 2 + 12 * i do
      <<tag::binary-size(2), type::binary-size(2), n::binary-size(4), value::binary>> =
        binary_part(tiff, position, 12)

      {position, int(tag, endian), int(type, endian), int(n, endian), value}
    end
  end

  defp int(bytes, endian), do: :binary.decode_unsigned(bytes, endian)
  defp encode(count, :little), do: <<count::16-little>>
  defp encode(count, :big), do: <<count::16-big>>

  # A file can say any size, up to gigabytes.
  defp blank({at, size}, binary) when at + size <= byte_size(binary),
    do: put(binary, at, <<0::size(size)-unit(8)>>)

  defp blank(_range, _binary), do: raise(ArgumentError, "a value past the end")

  defp put(binary, at, new) do
    after_new = at + byte_size(new)

    [
      binary_part(binary, 0, at),
      new,
      binary_part(binary, after_new, byte_size(binary) - after_new)
    ]
    |> IO.iodata_to_binary()
  end
end
