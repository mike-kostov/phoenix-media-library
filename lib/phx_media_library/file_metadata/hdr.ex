defmodule PhxMediaLibrary.FileMetadata.Hdr do
  @moduledoc false
  # An HDR photo is a normal picture and a "gain map", a small picture that says
  # which parts of it a screen may show brighter, and by how much. The numbers
  # to use it with are in the metadata, in one or more of three ways: ISO's own
  # block, XMP as Adobe and Google write it, or XMP and a maker note as Apple
  # does. They are kept, and nothing else of the metadata they are in.

  @iso "urn:iso:std:iso:ts:21496:-1\0"

  @adobe ~w(Version GainMapMin GainMapMax Gamma OffsetSDR OffsetHDR HDRCapacityMin
            HDRCapacityMax BaseRenditionIsHDR)
  @apple ~w(HDRGainMapVersion HDRGainMapHeadroom)
  @apple_image "urn:com:apple:photo:2020:aux:hdrgainmap"
  @apple_formats ~w(NativeFormat StoredFormat)

  @value ~S"[-+0-9.eE]{1,32}|True|False|true|false"

  # The XMP of a gain map is less than one KB.
  @max_xmp 100_000

  @doc """
  ISO's block, the payload of a JPEG's segment, with only its numbers, or `nil`
  for another segment. In the picture itself, it is only a version.
  """
  @spec iso(binary()) :: binary() | nil
  def iso(<<@iso, versions::binary-size(4)>>), do: @iso <> versions

  # After the versions, a byte says whether there are numbers for one color or
  # for three, and whether each is a fraction or they share one denominator.
  def iso(<<@iso, block::binary>> = payload) do
    with <<_versions::32, three::1, _::3, shared::1, _::3, _::binary>> <- block,
         colors = 1 + 2 * three,
         size = if(shared == 1, do: 17 + 20 * colors, else: 21 + 40 * colors),
         true <- byte_size(block) >= size do
      binary_part(payload, 0, byte_size(@iso) + size)
    else
      _ -> nil
    end
  end

  def iso(_payload), do: nil

  @doc """
  Whether numbers from `iso/1` or `xmp/2` are those of a gain map, and not the
  version, which the picture itself has too.
  """
  @spec gain_map?(binary() | nil) :: boolean()
  def gain_map?(nil), do: false
  def gain_map?(<<@iso, block::binary>>), do: byte_size(block) > 4
  def gain_map?(xmp), do: xmp =~ "hdrgm:GainMapMax" or apple?(xmp)

  @doc "Whether numbers from `xmp/2` are Apple's, which need the maker note too."
  @spec apple?(binary() | nil) :: boolean()
  def apple?(xmp), do: xmp != nil and xmp =~ "HDRGainMap:"

  @doc """
  XMP with only the numbers for a gain map, or `nil` when it has none. In the
  XMP of the picture itself, Google's readers also look for the gain map's
  size in bytes.

  Apple's numbers stay as they were written: an iPhone writes elements, and
  libvips finds nothing else in a JPEG. With `:short`, for a HEIC, whose XMP
  can't grow, they become attributes, which Apple's readers take too.
  """
  @spec xmp(binary(), pos_integer() | nil, :as_written | :short) :: binary() | nil
  def xmp(xmp, gain_map_size \\ nil, form \\ :as_written) do
    if byte_size(xmp) <= @max_xmp and xmp =~ ~r/hdrgm:|HDRGainMap:/ do
      adobe =
        for name <- @adobe, {_, values} <- [values(xmp, "hdrgm:" <> name)], do: {name, values}

      apple = for name <- @apple, found = value(xmp, "HDRGainMap:" <> name), do: found

      if adobe != [] or apple != [],
        do: packet([adobe(adobe, gain_map_size), apple(apple, xmp, form)])
    end
  end

  # A property is an attribute, an element, or an element with a list of three
  # values, for red, green and blue. {:attribute | :element, values}, or nil.
  defp values(xmp, name) do
    attribute = ~r/\b#{name}\s{0,9}=\s{0,9}["'](#{@value})["']/

    with nil <- Regex.run(attribute, xmp, capture: :all_but_first),
         {_, _} = start <- :binary.match(xmp, "<#{name}>"),
         [_ | _] = found <- Regex.scan(~r/>\s*(#{@value})\s*</, content(xmp, start, name)) do
      {:element, for([_, value] <- Enum.take(found, 3), do: value)}
    else
      [value] -> {:attribute, [value]}
      _none -> nil
    end
  end

  defp value(xmp, name) do
    with {form, [value | _]} <- values(xmp, name), do: {form, name, value}
  end

  # From the end of the opening tag to the start of the closing one.
  defp content(xmp, {at, size}, name) do
    after_it = binary_part(xmp, at + size - 1, min(1_000, byte_size(xmp) - at - size + 1))

    case :binary.split(after_it, "</#{name}>") do
      [content, _] -> content <> "<"
      [_unclosed] -> ""
    end
  end

  # {attributes, elements} of each kind.
  defp adobe([], _gain_map_size), do: {[], []}

  defp adobe(properties, gain_map_size) do
    {single, lists} = Enum.split_with(properties, fn {_name, values} -> length(values) == 1 end)

    container =
      if gain_map_size,
        do: [
          ~s( xmlns:Container="http://ns.google.com/photos/1.0/container/"),
          ~s( xmlns:Item="http://ns.google.com/photos/1.0/container/item/")
        ],
        else: []

    lists =
      for {name, values} <- lists do
        items = for value <- values, do: "<rdf:li>#{value}</rdf:li>"
        "<hdrgm:#{name}><rdf:Seq>#{items}</rdf:Seq></hdrgm:#{name}>"
      end

    {[
       ~s( xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/"),
       container,
       for({name, [value]} <- single, do: attribute("hdrgm:" <> name, value))
     ], [lists, directory(gain_map_size)]}
  end

  defp directory(nil), do: []

  defp directory(size) do
    item = fn semantic, more ->
      ~s(<rdf:li rdf:parseType="Resource"><Container:Item Item:Semantic="#{semantic}" ) <>
        ~s(Item:Mime="image/jpeg"#{more}/></rdf:li>)
    end

    [
      "<Container:Directory><rdf:Seq>",
      item.("Primary", ""),
      item.("GainMap", ~s( Item:Length="#{size}")),
      "</rdf:Seq></Container:Directory>"
    ]
  end

  defp apple([], _xmp, _form), do: {[], []}

  defp apple(numbers, xmp, form) do
    image = apple_image(xmp)
    namespace = if image != [], do: ~s( xmlns:apdi="http://ns.apple.com/pixeldatainfo/1.0/")

    {attributes, elements} =
      Enum.split_with(image ++ numbers, fn {written, _name, _value} ->
        form == :short or written == :attribute
      end)

    {[
       ~s( xmlns:HDRGainMap="http://ns.apple.com/HDRGainMap/1.0/"),
       namespace || [],
       for({_, name, value} <- attributes, do: attribute(name, value))
     ], for({_, name, value} <- elements, do: "<#{name}>#{value}</#{name}>")}
  end

  # Says that this image is the gain map.
  defp apple_image(xmp) do
    if xmp =~ @apple_image do
      form = if xmp =~ "<apdi:AuxiliaryImageType>", do: :element, else: :attribute
      formats = for name <- @apple_formats, found = value(xmp, "apdi:" <> name), do: found
      [{form, "apdi:AuxiliaryImageType", @apple_image} | formats]
    else
      []
    end
  end

  defp attribute(name, value), do: ~s( #{name}="#{value}")

  defp packet(kinds) do
    {attributes, elements} = Enum.unzip(kinds)

    description =
      if IO.iodata_length(elements) == 0,
        do: [attributes, "/>"],
        else: [attributes, ">", elements, "</rdf:Description>"]

    IO.iodata_to_binary([
      ~s(<x:xmpmeta xmlns:x="adobe:ns:meta/">),
      ~s(<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">),
      ~s(<rdf:Description rdf:about=""),
      description,
      "</rdf:RDF></x:xmpmeta>"
    ])
  end

  # -- The index of a JPEG with several images ---------------------------------

  # The index (CIPA DC-007, "MPF") says where each image is, counted from its
  # own ninth byte: after the segment's four and "MPF\0".
  @index_start 8

  @doc "The size of an index of this many images, with its segment's header."
  @spec index_size(pos_integer()) :: pos_integer()
  def index_size(images), do: 4 + 4 + 50 + 16 * images

  @doc """
  An index of images given as `{attributes, position, size}`, for a segment at
  `at`. The first is the picture itself.
  """
  @spec index([{non_neg_integer(), non_neg_integer(), pos_integer()}], non_neg_integer()) ::
          binary()
  def index([{attributes, 0, size} | others] = images, at) do
    count = length(images)

    entries =
      for {attributes, position, size} <- others, into: <<>> do
        <<attributes::32, size::32, position - at - @index_start::32, 0::32>>
      end

    <<"MPF\0MM", 42::16, 8::32, 3::16, 0xB000::16, 7::16, 4::32, "0100", 0xB001::16, 4::16, 1::32,
      count::32, 0xB002::16, 7::16, count * 16::32, 50::32, 0::32, attributes::32, size::32,
      0::64, entries::binary>>
  end

  @doc "What an index for a segment at `at` says, as `index/2` takes it."
  @spec read_index(binary(), non_neg_integer()) ::
          [{non_neg_integer(), non_neg_integer(), non_neg_integer()}]
  def read_index(<<"MPF\0", tiff::binary>>, at) do
    {endian, table} =
      case tiff do
        <<"II", 42::16-little, table::32-little, _::binary>> -> {:little, table}
        <<"MM", 42::16-big, table::32-big, _::binary>> -> {:big, table}
      end

    int = &:binary.decode_unsigned(&1, endian)
    count = int.(binary_part(tiff, table, 2))

    {size, start} =
      Enum.find_value(1..min(count, 16)//1, {0, 0}, fn nth ->
        <<tag::binary-size(2), _type::16, size::binary-size(4), start::binary-size(4)>> =
          binary_part(tiff, table + 2 + 12 * (nth - 1), 12)

        if int.(tag) == 0xB002, do: {int.(size), int.(start)}
      end)

    for <<attributes::binary-size(4), size::binary-size(4), position::binary-size(4),
          _::32 <-
            binary_part(tiff, start, min(size, 16 * 64))>> do
      position = int.(position)
      {int.(attributes), if(position == 0, do: 0, else: position + at + @index_start), int.(size)}
    end
  rescue
    _ in [ArgumentError, CaseClauseError, MatchError] -> []
  end
end
