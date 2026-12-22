defmodule PhxMediaLibrary.FileMetadata.Webp do
  @moduledoc false
  # A WebP is a RIFF file: a list of chunks. The first one of an extended
  # WebP, VP8X, has a bit for each kind of metadata the file holds.

  import Bitwise

  alias PhxMediaLibrary.FileMetadata

  @picture ["VP8X", "VP8 ", "VP8L", "ALPH", "ANIM", "ANMF", "ICCP"]

  @exif_bit 0x08
  @xmp_bit 0x04

  @spec strip(binary(), [FileMetadata.part()]) :: {:ok, iodata()} | {:error, :malformed}
  def strip(<<"RIFF", size::32-little, "WEBP", rest::binary>>, parts) when size >= 4 do
    with {:ok, chunks} <-
           chunks(
             binary_part(rest, 0, min(size - 4, byte_size(rest))),
             [],
             FileMetadata.max_parts()
           ) do
      chunks = Enum.flat_map(chunks, &edit(&1, parts))
      types = Enum.map(chunks, &elem(&1, 0))
      body = Enum.map(chunks, &chunk(&1, types))
      {:ok, ["RIFF", <<IO.iodata_length(body) + 4::32-little>>, "WEBP", body]}
    end
  end

  defp chunks(<<>>, acc, _left), do: {:ok, Enum.reverse(acc)}

  defp chunks(<<type::binary-size(4), size::32-little, rest::binary>>, acc, left)
       when left > 0 and byte_size(rest) >= size do
    <<data::binary-size(^size), rest::binary>> = rest
    # Chunks start at even positions; some writers leave out the last pad.
    padding = min(rem(size, 2), byte_size(rest))
    <<_::binary-size(^padding), rest::binary>> = rest
    chunks(rest, [{type, data} | acc], left - 1)
  end

  defp chunks(_cut_off, _acc, _left), do: {:error, :malformed}

  defp edit({"EXIF", data}, parts) do
    # The prefix is JPEG's, and some writers add it here too.
    {prefix, tiff} =
      case data do
        <<"Exif\0\0", tiff::binary>> -> {"Exif\0\0", tiff}
        tiff -> {"", tiff}
      end

    case FileMetadata.exif(tiff, parts) do
      nil -> []
      tiff -> [{"EXIF", prefix <> tiff}]
    end
  end

  defp edit({type, data} = chunk, parts) do
    cond do
      type in @picture -> [chunk]
      :editor_meta in parts -> []
      :gps not in parts -> [chunk]
      type == "XMP " -> xmp(FileMetadata.xmp_without_gps(data))
      FileMetadata.gps_data?(data) -> []
      true -> [chunk]
    end
  end

  defp xmp(nil), do: []
  defp xmp(xmp), do: [{"XMP ", xmp}]

  defp chunk({"VP8X", <<flags, rest::binary>>}, types) do
    flags = flags |> flag(@exif_bit, "EXIF" in types) |> flag(@xmp_bit, "XMP " in types)
    riff("VP8X", <<flags, rest::binary>>)
  end

  defp chunk({type, data}, _types), do: riff(type, data)

  defp flag(flags, bit, true), do: flags ||| bit
  defp flag(flags, bit, false), do: flags &&& bnot(bit)

  defp riff(type, data) do
    padding = if rem(byte_size(data), 2) == 1, do: [0], else: []
    [type, <<byte_size(data)::32-little>>, data | padding]
  end
end
