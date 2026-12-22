defmodule PhxMediaLibrary.FileMetadata.Png do
  @moduledoc false
  # A PNG is a list of chunks, each with a checksum.

  alias PhxMediaLibrary.FileMetadata

  # What changes how the picture looks, besides the critical chunks, whose
  # names start with a capital: transparency, colors, resolution, animation.
  @picture ~w(tRNS cHRM gAMA iCCP sBIT sRGB cICP mDCV cLLI bKGD hIST pHYs sPLT acTL fcTL fdAT)

  @text ~w(iTXt tEXt zTXt)

  # What compressed text may grow to, for all of a file.
  @max_text 10_000_000

  @spec strip(binary(), [FileMetadata.part()]) :: {:ok, iodata()} | {:error, :malformed}
  def strip(<<signature::binary-size(8), rest::binary>>, parts) do
    with {:ok, chunks} <- chunks(rest, [], FileMetadata.max_parts()) do
      {edited, _left} = Enum.map_reduce(chunks, @max_text, &edit(&1, &2, parts))
      {:ok, [signature | edited]}
    end
  end

  # What follows the last chunk isn't part of the image.
  defp chunks(<<size::32, type::binary-size(4), rest::binary>>, acc, left)
       when left > 0 and byte_size(rest) >= size + 4 do
    <<data::binary-size(^size), crc::binary-size(4), rest::binary>> = rest
    acc = [{type, data, crc} | acc]
    if type == "IEND", do: {:ok, Enum.reverse(acc)}, else: chunks(rest, acc, left - 1)
  end

  # Cut off in the picture: shown as far as it goes.
  defp chunks(<<_::32, "IDAT", _::binary>> = picture, acc, left) when left > 0,
    do: {:ok, Enum.reverse(acc, [{:raw, picture}])}

  defp chunks(_cut_off, acc, left) do
    if left > 0 and List.keymember?(acc, "IDAT", 0),
      do: {:ok, Enum.reverse(acc)},
      else: {:error, :malformed}
  end

  # With how much text may still be inflated.
  defp edit({:raw, picture}, left, _parts), do: {picture, left}

  defp edit({"eXIf", tiff, _crc} = chunk, left, parts) do
    case FileMetadata.exif(tiff, parts) do
      ^tiff -> {chunk(chunk), left}
      nil -> {[], left}
      edited -> {chunk("eXIf", edited), left}
    end
  end

  defp edit({<<first, _::binary>> = type, data, _crc} = chunk, left, parts) do
    cond do
      first in ?A..?Z or type in @picture -> {chunk(chunk), left}
      type in @text -> edit_text(chunk, data, left, parts)
      :editor_meta in parts -> {[], left}
      :gps in parts and FileMetadata.gps_data?(data) -> {[], left}
      true -> {chunk(chunk), left}
    end
  end

  # ImageMagick's copy of a profile, as hexadecimal text.
  defp edit_text(chunk, "Raw profile type " <> data, left, parts) do
    [name | _] = :binary.split(data, <<0>>)

    cond do
      name in ~w(icc icm) -> {chunk(chunk), left}
      name in ~w(exif APP1) and :exif not in parts -> edit_profile(chunk, name, left, parts)
      :editor_meta in parts -> {[], left}
      true -> edit_profile(chunk, name, left, parts)
    end
  end

  defp edit_text(chunk, data, left, parts) do
    cond do
      :editor_meta in parts -> {[], left}
      # ImageMagick also writes each EXIF tag as text.
      :exif in parts and String.starts_with?(data, "exif:") -> {[], left}
      :gps in parts -> text_without_gps(chunk, data, left)
      true -> {chunk(chunk), left}
    end
  end

  defp text_without_gps(
         {"iTXt", _, _} = chunk,
         <<"XML:com.adobe.xmp\0", 0, rest::binary>>,
         left
       ) do
    case FileMetadata.xmp_without_gps(rest) do
      ^rest -> {chunk(chunk), left}
      nil -> {[], left}
      xmp -> {chunk("iTXt", <<"XML:com.adobe.xmp\0", 0, xmp::binary>>), left}
    end
  end

  defp text_without_gps(chunk, "XML:com.adobe.xmp\0" <> _, left) do
    case text(chunk, left) do
      {:ok, xmp, left} -> {if(FileMetadata.gps?(xmp), do: [], else: chunk(chunk)), left}
      {:error, left} -> {[], left}
    end
  end

  defp text_without_gps(chunk, data, left) do
    case text(chunk, left) do
      {:ok, text, left} ->
        {if(gps_text?(data) or gps_text?(text), do: [], else: chunk(chunk)), left}

      {:error, left} ->
        {[], left}
    end
  end

  defp gps_text?(text), do: FileMetadata.gps?(text) or text =~ ~r/\bgps/i

  # An empty line, the name, the length and the profile, each on its own line.
  defp edit_profile(chunk, name, left, parts) do
    case text(chunk, left) do
      {:ok, text, left} -> {edit_profile_text(chunk, name, text, parts), left}
      {:error, left} -> {[], left}
    end
  end

  defp edit_profile_text(chunk, name, text, parts) do
    with [_, _name, _size, hex] <- String.split(text, "\n", parts: 4),
         {:ok, profile} <-
           hex |> FileMetadata.without_bytes(~c" \n\r") |> Base.decode16(case: :mixed),
         edited when edited != nil <- edited_profile(profile, parts) do
      if edited == profile, do: chunk(chunk), else: profile_chunk(name, edited)
    else
      _nothing_left -> []
    end
  end

  defp edited_profile("Exif\0\0" <> tiff, parts) do
    if edited = FileMetadata.exif(tiff, parts), do: "Exif\0\0" <> edited
  end

  defp edited_profile(<<start::binary-size(4), _::binary>> = tiff, parts)
       when start in ["II*\0", "MM\0*"],
       do: FileMetadata.exif(tiff, parts)

  defp edited_profile(profile, parts) do
    if :editor_meta not in parts and not FileMetadata.gps?(profile) and
         not FileMetadata.gps_data?(profile),
       do: profile
  end

  defp profile_chunk(name, profile) do
    hex = Base.encode16(profile, case: :lower)
    text = "\n#{name}\n#{String.pad_leading("#{byte_size(profile)}", 8)}\n#{hex}\n"
    chunk("zTXt", ["Raw profile type ", name, 0, 0, :zlib.compress(text)])
  end

  # The text of a chunk, and how much more may be inflated.
  defp text({type, data, _crc}, left) do
    with [_keyword, rest] <- :binary.split(data, <<0>>),
         {kind, text} when kind in [:plain, :compressed] <- content(type, rest) do
      if kind == :plain, do: {:ok, text, left}, else: inflate(text, left)
    else
      _cut_off -> {:error, left}
    end
  end

  defp content("tEXt", text), do: {:plain, text}
  defp content("zTXt", <<_method, compressed::binary>>), do: {:compressed, compressed}

  defp content("iTXt", <<compressed, _method, rest::binary>>) do
    with [_language, rest] <- :binary.split(rest, <<0>>),
         [_keyword, text] <- :binary.split(rest, <<0>>),
         do: {if(compressed == 0, do: :plain, else: :compressed), text}
  end

  defp content(_type, _cut_off), do: :error

  # A few bytes can grow to gigabytes, so there is a limit. What can't be read
  # is removed.
  defp inflate(compressed, left) do
    zlib = :zlib.open()

    try do
      :zlib.inflateInit(zlib)
      inflate(zlib, compressed, [], left)
    rescue
      _ in ErlangError -> {:error, 0}
    after
      :zlib.close(zlib)
    end
  end

  defp inflate(zlib, input, text, left) when left > 0 do
    case :zlib.safeInflate(zlib, input) do
      {:continue, output} ->
        inflate(zlib, [], [text, output], left - IO.iodata_length(output))

      {:finished, output} ->
        {:ok, IO.iodata_to_binary([text, output]), left - IO.iodata_length(output)}
    end
  end

  defp inflate(_zlib, _input, _text, _left), do: {:error, 0}

  defp chunk({type, data, crc}), do: [<<byte_size(data)::32>>, type, data, crc]

  defp chunk(type, data),
    do: [<<IO.iodata_length(data)::32>>, type, data, <<:erlang.crc32([type, data])::32>>]
end
