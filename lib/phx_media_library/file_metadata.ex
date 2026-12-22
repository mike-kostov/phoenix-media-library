defmodule PhxMediaLibrary.FileMetadata do
  @moduledoc false
  # Removes what an image file says besides its picture (spec 06), by editing
  # the file's own structure: the picture's bytes are copied as they are, never
  # encoded again, so nothing is lost and no image library is needed.
  #
  # What to remove is a list, as `Config.strip_metadata/1` returns it:
  #
  #   * `:gps`: the GPS position in EXIF and XMP
  #   * `:exif`: all EXIF
  #   * `:editor_meta`: what editors leave: XMP, IPTC, Photoshop's blocks,
  #     comments, text, content credentials, and anything else that doesn't
  #     change the picture. The EXIF stays
  #
  # What the picture needs to look right always stays: the color profile, the
  # orientation of a photo that lies on its side, and the HDR gain map with the
  # numbers it is used with (`FileMetadata.Hdr`).

  alias PhxMediaLibrary.FileMetadata.{Exif, Heif, Jpeg, Png, Webp}

  @type part :: :exif | :gps | :editor_meta

  @doc """
  The file without `parts`: `{:ok, content}`, or `:unchanged` when it has none
  of them. `{:error, :unsupported}` for a format this can't edit, and
  `{:error, :malformed}` for a file it can't follow.
  """
  @spec strip(binary(), [part()]) ::
          {:ok, binary()} | :unchanged | {:error, :unsupported | :malformed}
  def strip(_content, []), do: :unchanged

  def strip(content, parts) do
    case format(content) do
      nil -> {:error, :unsupported}
      format -> strip(content, parts, format)
    end
  end

  defp strip(content, parts, format) do
    with {:ok, stripped} <- format.strip(content, parts) do
      stripped = IO.iodata_to_binary(stripped)
      if stripped == content, do: :unchanged, else: {:ok, stripped}
    end
  rescue
    # A length that points past the end of the file, or a missing field.
    _ in [MatchError, ArgumentError, FunctionClauseError] -> {:error, :malformed}
  end

  defp format(<<0xFF, 0xD8, _::binary>>), do: Jpeg
  defp format(<<0x89, "PNG\r\n", 0x1A, "\n", _::binary>>), do: Png
  defp format(<<"RIFF", _::32, "WEBP", _::binary>>), do: Webp

  # A file names a few brands, of four bytes each.
  defp format(<<size::32, "ftyp", _::binary>> = content)
       when size >= 8 and size <= byte_size(content),
       do: if(Heif.brand?(binary_part(content, 8, min(size - 8, 1_024))), do: Heif)

  defp format(_other), do: nil

  # -- For the formats -------------------------------------------------------

  @doc """
  The most parts (segments, chunks, boxes) a file may have. Photos have
  hundreds; a file of nothing but empty ones would fill the memory.
  """
  @spec max_parts() :: pos_integer()
  def max_parts, do: 100_000

  @doc "Whether files of this type can be edited."
  @spec format?(String.t()) :: boolean()
  def format?(mime_type),
    do: mime_type in ~w(image/jpeg image/png image/webp image/avif image/heic image/heif)

  @doc """
  An EXIF block (a TIFF) without `parts`, or `nil` when nothing is left. With
  `apple_hdr?`, what Apple's HDR photos need of it is left too.
  """
  @spec exif(binary(), [part()], boolean()) :: binary() | nil
  def exif(tiff, parts, apple_hdr? \\ false) do
    cond do
      :exif not in parts -> Exif.without(tiff, parts)
      apple_hdr? -> Exif.orientation_and_headroom(tiff)
      true -> Exif.orientation_only(tiff)
    end
  end

  # A property such as exif:GPSLatitude, geo:lat or drone-dji:LRFTargetLat, as
  # an attribute or as an element. The lengths have limits, as a file made for
  # it could keep an endless search busy.
  # Not the declaration of a namespace, which other properties may need.
  @prefix ~S"(?<![\w-])(?!xmlns:)[\w-]{1,40}"
  @name ~S"(?:(?i:gps)[\w-]{0,40}|(?i:lat|lon|long|lat_long|latitude|longitude|longtitude)|" <>
          ~S"[\w-]{0,40}(?:Lat|Lon|Long|Latitude|Longitude|Longtitude))"

  # XMP is a few KB; Photoshop's, with its history, can be longer.
  @max_xmp 2_000_000

  @doc """
  XMP without a GPS position, as long as before, or `nil` when the position
  can't be told from the rest.
  """
  @spec xmp_without_gps(binary()) :: binary() | nil
  def xmp_without_gps(xmp) do
    cond do
      not gps?(xmp) ->
        xmp

      byte_size(xmp) > @max_xmp ->
        nil

      true ->
        attribute = ~r/#{@prefix}:#{@name}\s{0,9}=\s{0,9}(?:"[^"]{0,200}"|'[^']{0,200}')/
        element = ~r/<(#{@prefix}:#{@name})\b[^>]{0,200}>.{0,500}?<\/\1\s{0,9}>/s
        blank = &String.duplicate(" ", byte_size(&1))
        without = Regex.replace(attribute, xmp, blank)
        without = Regex.replace(element, without, fn found, _name -> blank.(found) end)

        if gps?(without), do: nil, else: without
    end
  end

  @doc """
  Whether XMP, in UTF-8 or UTF-16, has a property with a position. The three
  letters alone also turn up in the thumbnails XMP can hold.
  """
  @spec gps?(binary()) :: boolean()
  def gps?(xmp), do: without_bytes(xmp, [0]) =~ ~r/(?<!xmlns):#{@name}[\s=>\/]|<georss:/

  @doc """
  `binary` without these bytes. Made byte by byte, as a list of where each is
  can be a hundred times as long as the file.
  """
  @spec without_bytes(binary(), [byte()]) :: binary()
  def without_bytes(binary, bytes) do
    if :binary.match(binary, Enum.map(bytes, &<<&1>>)) == :nomatch,
      do: binary,
      else: for(<<byte <- binary>>, byte not in bytes, into: <<>>, do: <<byte>>)
  end

  @doc """
  Whether data of another kind, such as content credentials, has a position:
  the name of a GPS property, or the EXIF that Photoshop's blocks can hold.
  """
  @spec gps_data?(binary()) :: boolean()
  def gps_data?(data) do
    data =~ ~r/gps_?(?:lat|long|pos|coord|info)/i or exif_data?(data)
  end

  @doc "Whether it is Photoshop's blocks with EXIF among them."
  @spec exif_data?(binary()) :: boolean()
  def exif_data?(data),
    do: :binary.match(data, [<<"8BIM", 0x0422::16>>, <<"8BIM", 0x0423::16>>]) != :nomatch
end
