defmodule PhxMediaLibrary.FileMetadataTest do
  # Spec 06: metadata is cut out of the file, and the picture isn't touched.
  use ExUnit.Case, async: true

  import PhxMediaLibrary.Fixtures

  alias PhxMediaLibrary.FileMetadata
  alias Vix.Vips.Foreign
  alias Vix.Vips.Image, as: VipsImage

  @all [:gps, :exif, :editor_meta]
  @heic Path.expand("../fixtures/phone.heic", __DIR__)

  # The position as EXIF holds it: 42/1, 41/1, 30/1.
  @position_big <<42::32, 1::32, 41::32, 1::32, 30::32, 1::32>>
  @position_little <<42::32-little, 1::32-little, 41::32-little, 1::32-little, 30::32-little,
                     1::32-little>>

  for format <- [:jpg, :png, :webp, :avif, :heic] do
    describe "a #{format} photo" do
      setup do
        content = photo(unquote(format))
        assert "exif-ifd3-GPSLatitude" in fields(content)
        assert "exif-ifd0-Make" in fields(content)
        %{content: content}
      end

      test ":all leaves only how it is turned", %{content: content} do
        assert {:ok, stripped} = FileMetadata.strip(content, @all)

        refute Enum.any?(fields(stripped), &(&1 =~ ~r/GPS|Make|iptc/))
        refute stripped =~ "xmpmeta"
        assert same_picture?(stripped, content)
        assert FileMetadata.strip(stripped, @all) == :unchanged
      end

      test ":gps leaves everything but the position", %{content: content} do
        assert {:ok, stripped} = FileMetadata.strip(content, [:gps])

        refute Enum.any?(fields(stripped), &(&1 =~ "GPS"))
        assert fields(content) -- fields(stripped) == gps_fields(content)
        assert "xmp-data" in fields(stripped)
        assert byte_size(stripped) == byte_size(content)
        assert same_picture?(stripped, content)
        assert FileMetadata.strip(stripped, [:gps]) == :unchanged
      end

      test ":editor_meta leaves the EXIF, position included", %{content: content} do
        assert {:ok, stripped} = FileMetadata.strip(content, [:editor_meta])

        assert "exif-ifd3-GPSLatitude" in fields(stripped)
        assert "exif-ifd0-Make" in fields(stripped)
        refute stripped =~ "xmpmeta"
        refute stripped =~ "Photoshop"
        assert same_picture?(stripped, content)
        assert FileMetadata.strip(stripped, [:editor_meta]) == :unchanged
      end

      test ":exif leaves what editors wrote", %{content: content} do
        assert {:ok, stripped} = FileMetadata.strip(content, [:exif])

        refute Enum.any?(fields(stripped), &(&1 =~ ~r/GPS|Make/))
        assert "xmp-data" in fields(stripped)
        assert same_picture?(stripped, content)
        assert FileMetadata.strip(stripped, [:exif]) == :unchanged
      end

      test ":gps and :editor_meta together leave the camera", %{content: content} do
        assert {:ok, stripped} = FileMetadata.strip(content, [:gps, :editor_meta])

        refute Enum.any?(fields(stripped), &(&1 =~ "GPS"))
        assert "exif-ifd0-Make" in fields(stripped)
        refute stripped =~ "xmpmeta"
      end

      test "nothing to remove changes nothing", %{content: content} do
        assert FileMetadata.strip(content, []) == :unchanged
      end

      # Uploads are anyone's bytes: whatever is wrong with them, this returns.
      test "a damaged file is refused or edited, never raises", %{content: content} do
        :rand.seed(:exsss, {1, 2, 3})

        for _ <- 1..400, parts <- [@all, [:gps]] do
          at = :rand.uniform(min(byte_size(content), 1_200)) - 1
          <<before::binary-size(^at), _, rest::binary>> = content
          damaged = <<before::binary, :rand.uniform(256) - 1, rest::binary>>
          cut = binary_part(damaged, 0, :rand.uniform(byte_size(damaged)))

          for file <- [damaged, cut] do
            assert match?({:ok, _}, FileMetadata.strip(file, parts)) or
                     FileMetadata.strip(file, parts) in [
                       :unchanged,
                       {:error, :malformed},
                       {:error, :unsupported}
                     ]
          end
        end
      end
    end
  end

  test "a photo that lies on its side is still turned, one that doesn't has no EXIF" do
    for format <- [:jpg, :png, :webp], orientation <- 1..8 do
      {:ok, stripped} =
        [format: format, orientation: orientation]
        |> create_phone_photo()
        |> read()
        |> FileMetadata.strip(@all)

      {:ok, image} = VipsImage.new_from_buffer(stripped)

      if orientation == 1,
        do: refute("orientation" in fields(stripped)),
        else: assert(VipsImage.header_value(image, "orientation") == {:ok, orientation})
    end
  end

  test "a color profile stays" do
    <<0xFF, 0xD8, rest::binary>> = read(create_photo_with_profile())
    content = <<0xFF, 0xD8, 0xFF, 0xFE, 9::16, "comment", rest::binary>>
    assert {:ok, stripped} = FileMetadata.strip(content, @all)
    assert "icc-profile-data" in fields(stripped)
    refute stripped =~ "comment"
  end

  test "a WebP says which metadata is left in it" do
    webp = read(create_phone_photo(format: :webp, orientation: 1))

    for {parts, exif, xmp} <- [{@all, 0, 0}, {[:editor_meta], 1, 0}, {[:gps], 1, 1}] do
      assert <<"RIFF", _::32, "WEBPVP8X", 10::32-little, _::4, ^exif::1, ^xmp::1, _::bitstring>> =
               stripped(webp, parts)
    end
  end

  test "an animation keeps its frames" do
    {:ok, content} = :webp |> create_animated_image() |> read() |> FileMetadata.strip(@all)
    <<"RIFF", _size::32, body::binary>> = content
    xmp = "<x:xmpmeta/>"
    body = body <> "XMP " <> <<byte_size(xmp)::32-little>> <> xmp

    assert {:ok, stripped} =
             FileMetadata.strip(<<"RIFF", byte_size(body)::32-little, body::binary>>, @all)

    assert stripped == content
    assert Image.pages(Image.from_binary!(stripped)) == 3
  end

  describe "the GPS position in EXIF" do
    test "goes with its values, in either byte order" do
      for endian <- [:big, :little] do
        jpeg = with_segments([{0xE1, ["Exif\0\0", tiff(endian)]}])
        assert {:ok, stripped} = FileMetadata.strip(jpeg, [:gps])

        refute stripped =~ @position_big
        refute stripped =~ @position_little
        assert stripped =~ "Apple Camera"
        assert "exif-ifd0-Make" in fields(stripped)
        refute Enum.any?(fields(stripped), &(&1 =~ "GPS"))
      end
    end

    test "takes no memory for a value that says it has gigabytes" do
      <<head::binary-size(55), _count::32, rest::binary>> = tiff(:big)
      exif = <<head::binary, 0xFFFFFFFF::32, rest::binary>>
      {start, rest} = split(read(create_temp_image(format: :png)), 33)
      png = IO.iodata_to_binary([start, chunk("eXIf", exif), rest])

      before = :erlang.memory(:binary)
      assert stripped(png, [:gps]) == start <> rest
      assert :erlang.memory(:binary) - before < 50_000_000
    end

    test "goes with the XMP some editors put into EXIF" do
      xmp = ~s(<x:xmpmeta exif:GPSLatitude="42,41.5N"/>)

      exif =
        <<"MM", 42::16, 8::32, 2::16, 0x010F::16, 2::16, 13::32, 38::32, 0x02BC::16, 1::16,
          byte_size(xmp)::32, 51::32, 0::32, "Apple Camera\0", xmp::binary>>

      jpeg = with_segments([{0xE1, ["Exif\0\0", exif]}])

      for parts <- [[:gps], [:editor_meta]] do
        stripped = stripped(jpeg, parts)
        refute stripped =~ "42,41.5N"
        assert "exif-ifd0-Make" in fields(stripped)
      end

      # Without a position, it is an editor's.
      jpeg = with_segments([{0xE1, ["Exif\0\0", String.replace(exif, "GPSL", "Abcd")]}])
      assert FileMetadata.strip(jpeg, [:gps]) == :unchanged
      refute stripped(jpeg, [:editor_meta]) =~ "xmpmeta"
    end

    test "goes with all EXIF when its table points nowhere" do
      <<head::binary-size(30), _pointer::32, rest::binary>> = tiff(:big)
      jpeg = with_segments([{0xE1, ["Exif\0\0", head, <<0xFFFFFF::32>>, rest]}])

      assert {:ok, stripped} = FileMetadata.strip(jpeg, [:gps])
      refute stripped =~ @position_big
      refute stripped =~ "Exif"
    end
  end

  describe "the EXIF ImageMagick writes as text into a PNG" do
    setup do
      {start, rest} = split(stripped(read(create_temp_image(format: :png)), @all), 33)
      %{png: fn chunks -> IO.iodata_to_binary([start, chunks, rest]) end}
    end

    test "is edited like other EXIF", %{png: png} do
      with_exif = png.([raw_profile("exif", "Exif\0\0" <> tiff(:big))])

      assert FileMetadata.strip(with_exif, [:editor_meta]) == :unchanged
      assert FileMetadata.strip(with_exif, @all) == {:ok, png.([])}

      for parts <- [[:gps], [:gps, :editor_meta]] do
        stripped = stripped(with_exif, parts)
        assert checksums_right?(stripped)
        assert [_, compressed] = String.split(stripped, "Raw profile type exif\0\0")
        "\nexif\n" <> text = inflated(compressed)
        [size, hex | _] = text |> String.trim_leading() |> String.split("\n")
        exif = Base.decode16!(hex, case: :lower)
        assert byte_size(exif) == String.to_integer(size)
        assert exif =~ "Apple Camera"
        refute exif =~ @position_big
      end
    end

    test "goes with :exif, each tag of it too", %{png: png} do
      title = chunk("tEXt", "Title\0Vitosha")
      tags = [chunk("tEXt", "exif:Make\0Apple"), chunk("iTXt", "exif:GPSLatitude\0\0\0\0\00042")]
      with_exif = png.([tags, raw_profile("exif", "Exif\0\0" <> tiff(:big)), title])

      assert FileMetadata.strip(with_exif, [:exif]) == {:ok, png.([title])}
    end

    test "is next to other profiles, of which the colors stay", %{png: png} do
      colors = raw_profile("icc", "any profile")
      xmp = raw_profile("xmp", ~s(<x:xmpmeta tiff:Make="Apple"/>))
      position = raw_profile("xmp", ~s(<x:xmpmeta exif:GPSLatitude="42,41"/>))
      content = png.([colors, xmp, position])

      assert FileMetadata.strip(content, @all) == {:ok, png.([colors])}
      assert FileMetadata.strip(content, [:gps]) == {:ok, png.([colors, xmp])}
    end
  end

  test "EXIF whose values point into its own table keeps the orientation" do
    # IFD0 at 8 with the orientation and a GPS table at 38, whose value is at 0.
    exif =
      <<"MM", 42::16, 8::32, 2::16, 0x0112::16, 3::16, 1::32, 6::16, 0::16, 0x8825::16, 4::16,
        1::32, 38::32, 0::32, 1::16, 2::16, 5::16, 3::32, 0::32, 0::32>>

    jpeg = with_segments([{0xE1, ["Exif\0\0", exif]}])
    {:ok, image} = VipsImage.new_from_buffer(stripped(jpeg, [:gps]))
    assert VipsImage.header_value(image, "orientation") == {:ok, 6}
  end

  test "EXIF without a position still points to its second table" do
    <<head::binary-size(34), 0::32, rest::binary>> = tiff(:big)
    exif = <<head::binary, 93::32, rest::binary, 0::16, 0::32>>
    jpeg = with_segments([{0xE1, ["Exif\0\0", exif]}])

    # Two bytes of count and one entry after the header.
    assert [_, <<_::binary-size(22), 93::32, _::binary>>] =
             jpeg |> stripped([:gps]) |> String.split("Exif\0\0")
  end

  test "a photo is still turned when its EXIF isn't quite right" do
    entry = fn count, type, value ->
      <<"MM", 42::16, 8::32, count::16, 0x0112::16, type::16, 1::32, value::binary, 0::32>>
    end

    for exif <- [entry.(1, 4, <<6::32>>), entry.(9, 3, <<6::16, 0::16>>)] do
      jpeg = with_segments([{0xE1, ["Exif\0\0", exif]}])
      {:ok, image} = VipsImage.new_from_buffer(stripped(jpeg, @all))
      assert VipsImage.header_value(image, "orientation") == {:ok, 6}
    end
  end

  describe "a HEIC" do
    setup do
      %{heic: photo(:heic), video: box("moov", box("udta", "©xyz+42.6977+023.3219/"))}
    end

    test "loses the video of a motion photo, wherever it is", %{heic: heic, video: video} do
      motion = box("ftyp", "isom\0\0\0\0isom") <> box("mdat", "frames") <> video

      for parts <- [@all, [:gps], [:gps, :editor_meta]],
          extra <- [box("mpvd", motion), motion, box("sefd", "©xyz+42.6977"), motion <> video],
          do: assert(stripped(heic <> extra, parts) == stripped(heic, parts))
    end

    test "keeps its picture when a box before it is emptied", %{heic: heic} do
      # "free" and unknown boxes may be anywhere; positions count from the
      # start of the file, so nothing may move.
      {start, rest} = split(heic, 36)
      extra = box("uuid", "0123456789abcdef GPSLatitude")

      for parts <- [@all, [:gps]] do
        stripped = stripped(start <> extra <> moved(rest, byte_size(extra)), parts)
        refute stripped =~ "GPSLatitude"
        assert byte_size(stripped) == byte_size(heic) + byte_size(extra)
        assert {:ok, _} = VipsImage.new_from_buffer(stripped)
        refute Enum.any?(fields(stripped), &(&1 =~ "GPS"))
      end

      credentials = box("uuid", "0123456789abcdef c2pa")
      assert stripped(heic <> credentials, [:gps]) =~ "c2pa"
      refute stripped(heic <> credentials, [:editor_meta]) =~ "c2pa"
    end

    test "with a movie is cleaned in there, or refused", %{heic: heic, video: video} do
      track = fn kind ->
        hdlr = box("hdlr", <<0::64, kind::binary, 0::96, 0>>)
        box("trak", box("mdia", hdlr) <> box("udta", "©xyz+42.6977+023.3219/"))
      end

      for movie <- [video, box("moov", track.("pict") <> track.("auxv"))] do
        stripped = stripped(heic <> movie, @all)
        refute stripped =~ "+42.6977"
        assert byte_size(stripped) == byte_size(heic <> movie)
      end

      assert FileMetadata.strip(heic <> box("moov", track.("meta")), @all) ==
               {:error, :malformed}
    end

    test "loses other data and texts" do
      for {parts, data, left} <- [
            {@all, ~s({"place": "home"}), 0},
            {[:gps], ~s({"place": "home"}), 1},
            {[:gps], ~s({"GPSLatitude": 42.69}), 0}
          ] do
        stripped = heif([{"mime", "application/json\0", data}], "a title") |> stripped(parts)
        assert length(String.split(stripped, data)) - 1 == left
      end

      refute stripped(heif([], "Vitosha at home"), @all) =~ "Vitosha"
    end

    test "that shares its picture's bytes with metadata is refused" do
      shared = heif([{"mime", "application/json\0", :picture}], "")
      assert FileMetadata.strip(shared, @all) == {:error, :malformed}
    end

    test "that shares metadata with a box that goes is refused" do
      heic = heif([{"mime", "application/json\0", String.duplicate("a", 100)}], "")
      {at, 100} = :binary.match(heic, String.duplicate("a", 100))
      # The item starts in the box after the picture's data.
      position = <<at::32, 100::32>>
      assert [start, rest] = String.split(heic, position)
      heic = start <> <<at + 60::32, 100::32>> <> rest <> box("uuid", String.duplicate("b", 80))
      assert FileMetadata.strip(heic, [:editor_meta]) == {:error, :malformed}
    end

    test "is read where its items are within its own boxes" do
      exif = <<0::32, tiff(:big)::binary>>
      infe = box("infe", <<2, 0::24, 1::16, 0::16, "Exif", 0>>)
      iinf = box("iinf", <<0::32, 1::16, infe::binary>>)
      # Three bytes into the box, counted from there and not from the file.
      iloc =
        box(
          "iloc",
          <<1, 0::24, 0x44, 0x00, 1::16, 1::16, 1::16, 0::16, 1::16, 3::32>> <>
            <<byte_size(exif)::32>>
        )

      meta = box("meta", <<0::32>> <> iinf <> iloc <> box("idat", "abc" <> exif <> "def"))
      heic = box("ftyp", "heic\0\0\0\0heic") <> meta

      assert byte_size(stripped(heic, @all)) == byte_size(heic)
      refute stripped(heic, @all) =~ "Apple"
      stripped = stripped(heic, [:gps])
      assert stripped =~ "Apple Camera"
      refute stripped =~ @position_big
      assert stripped =~ "abc" and stripped =~ "def"
    end

    test "loses a second list of items, which nobody reads", %{heic: heic} do
      assert FileMetadata.strip(stripped(heic, @all) <> box("meta", "GPSLatitude"), @all) ==
               {:ok, stripped(heic, @all)}
    end

    test "loses text before its EXIF, and stays turned when there is little room" do
      turned = FileMetadata.exif(maker_note(6), [:exif])

      # Both numbers in the same eight bytes.
      short =
        <<"MM", 42::16, 8::32, 2::16, 0x0112::16, 3::16, 1::32, 6::16, 0::16, 0x8769::16, 4::16,
          1::32, 38::32, 0::32, 1::16, 0x927C::16, 7::16, 44::32, 56::32, 0::32, "Apple iOS\0",
          1::16, "MM", 2::16, 0x21::16, 10::16, 1::32, 0::32, 0x30::16, 10::16, 1::32, 0::32>>

      apple = {"mime", "application/rdf+xml\0", ~s(<a HDRGainMap:HDRGainMapVersion="65536"/>)}

      for {data, more} <- [
            {<<17::32, "Vitosha, at home,", turned::binary>>, []},
            {<<6::32, "Exif\0\0", turned::binary>>, []},
            {<<0::32, short::binary>>, [apple]}
          ] do
        heic = heif([{"Exif", "", data} | more], "")
        stripped = stripped(heic, @all)
        refute stripped =~ "Vitosha"
        assert stripped =~ turned
        assert FileMetadata.strip(stripped, @all) == :unchanged
      end
    end

    test "with extents beyond number is refused" do
      item = <<1::16, 0::16, 0::16, 65_535::16, 0::size(65_535 * 8)-unit(8)>>
      items = <<1, 0::24, 0x44, 0x00, 20::16, :binary.copy(item, 20)::binary>>
      meta = box("meta", <<0::32>> <> box("iloc", items))

      assert FileMetadata.strip(box("ftyp", "heic\0\0\0\0heic") <> meta, @all) ==
               {:error, :malformed}
    end
  end

  describe "the GPS position in XMP" do
    test "isn't three letters in a thumbnail" do
      xmp = ~s(<x:xmpmeta><xmpGImg:image>vwCGpGpsRWmx+gps/gps=</xmpGImg:image></x:xmpmeta>)
      jpeg = with_segments([{0xE1, ["http://ns.adobe.com/xap/1.0/\0", xmp]}])
      assert FileMetadata.strip(jpeg, [:gps]) == :unchanged
    end

    test "may be a drone's target, or misspelt as drones do" do
      xmp = ~s(<a drone-dji:LRFTargetLat="42.69" drone-dji:Longtitude="23.32" crs:Flat="1"/>)
      jpeg = with_segments([{0xE1, ["http://ns.adobe.com/xap/1.0/\0", xmp]}])
      stripped = stripped(jpeg, [:gps])
      for value <- ["42.69", "23.32"], do: refute(stripped =~ value)
      assert stripped =~ ~s(crs:Flat="1")
    end

    test "may be one property, or a point" do
      for xmp <- [~s(<a geo:lat_long="42.69,23.32"/>), "<georss:point>42.69 23.32</georss:point>"] do
        jpeg = with_segments([{0xE1, ["http://ns.adobe.com/xap/1.0/\0", xmp]}])
        refute stripped(jpeg, [:gps]) =~ "42.69"
      end
    end

    test "isn't the declaration of a namespace" do
      xmp = ~s(<a xmlns:gps="http://example.com/gps" gps:Speed="1"/>)
      jpeg = with_segments([{0xE1, ["http://ns.adobe.com/xap/1.0/\0", xmp]}])
      assert FileMetadata.strip(jpeg, [:gps]) == :unchanged
    end

    test "isn't three letters in a PNG's compressed XMP" do
      {start, rest} = split(read(create_temp_image(format: :png)), 33)
      xmp = :zlib.compress("<xmpGImg:image>vwCG+gps/aa</xmpGImg:image>")
      chunk = chunk("iTXt", "XML:com.adobe.xmp\0\x01\0\0\0" <> xmp)
      png = IO.iodata_to_binary([start, chunk, rest])
      assert FileMetadata.strip(png, [:gps]) == :unchanged
    end

    test "goes with XMP too long to search" do
      xmp = :binary.copy("<a:gps>", 1_000_000)
      <<"RIFF", _::32, body::binary>> = read(create_animated_image(:webp))
      body = body <> "XMP " <> <<byte_size(xmp)::32-little>> <> xmp
      webp = <<"RIFF", byte_size(body)::32-little, body::binary>>

      {time, stripped} = :timer.tc(fn -> stripped(webp, [:gps]) end)
      refute stripped =~ "a:gps"
      assert time < 1_000_000
    end

    test "goes in the older way to write it" do
      xmp = ~s(<x:xmpmeta geo:lat="42.69" a:latin="b"><geo:long>23.32</geo:long></x:xmpmeta>)
      jpeg = with_segments([{0xE1, ["http://ns.adobe.com/xap/1.0/\0", xmp]}])
      stripped = stripped(jpeg, [:gps])
      for value <- ["42.69", "23.32"], do: refute(stripped =~ value)
      assert stripped =~ ~s(a:latin="b")
    end

    test "goes as an attribute, an element and a drone's own property" do
      xmp =
        ~s(<x:xmpmeta><rdf:Description exif:GPSLatitude="42,41.5N" tiff:Make="Apple" ) <>
          ~s(drone-dji:GpsLongitude='23.3'><exif:GPSAltitude>550</exif:GPSAltitude>) <>
          ~s(<dc:title>Vitosha</dc:title></rdf:Description></x:xmpmeta>)

      jpeg = with_segments([{0xE1, ["http://ns.adobe.com/xap/1.0/\0", xmp]}])
      assert {:ok, stripped} = FileMetadata.strip(jpeg, [:gps])

      refute stripped =~ ~r/gps/i
      for value <- ["42,41.5N", "23.3", "550"], do: refute(stripped =~ value)
      for kept <- [~s(tiff:Make="Apple"), "Vitosha"], do: assert(stripped =~ kept)
      assert byte_size(stripped) == byte_size(jpeg)
    end

    test "takes the XMP with it when it can't be told apart" do
      utf16 = :unicode.characters_to_binary(~s(exif:GPSLatitude="42,41.5N"), :utf8, :utf16)
      jpeg = with_segments([{0xE1, ["http://ns.adobe.com/xap/1.0/\0", utf16]}])

      assert {:ok, stripped} = FileMetadata.strip(jpeg, [:gps])
      refute stripped =~ "ns.adobe.com"
    end

    test "is found when it is cut in two between segments" do
      header = ["http://ns.adobe.com/xmp/extension/\0", String.duplicate("A", 32), <<60::64>>]
      parts = ["<a exif:G", ~s(PSLatitude="42,41.5N"/>)]
      jpeg = with_segments(for part <- parts, do: {0xE1, [header, part]})

      assert {:ok, stripped} = FileMetadata.strip(jpeg, [:gps])
      refute stripped =~ "42,41.5N"
      assert stripped == plain_jpeg()
    end

    test "goes from a PNG with the text that may hold it" do
      png = read(create_temp_image(format: :png))

      # The signature and the first chunk.
      {start, rest} = split(png, 33)

      position = ~s(<a exif:GPSLatitude="42,41.5N"/>)

      texts = [
        chunk("iTXt", ~s(XML:com.adobe.xmp\0\0\0\0\0<a exif:GPSLatitude="42,41.5N" b:c="d"/>)),
        chunk("iTXt", "XML:com.adobe.xmp\0\x01\0\0\0" <> :zlib.compress(position)),
        chunk("zTXt", "XML:com.adobe.xmp\0\0" <> :zlib.compress(position)),
        chunk("tEXt", "XML:com.adobe.xmp\0" <> position),
        chunk("zTXt", "XML:com.adobe.xmp\0\0not compressed"),
        # Two hundred megabytes of zeros.
        chunk(
          "zTXt",
          "XML:com.adobe.xmp\0\0" <> :zlib.compress(:binary.copy(<<0>>, 200_000_000))
        ),
        chunk("zTXt", "Raw profile type exif\0\0hex"),
        # As ImageMagick writes EXIF.
        chunk("tEXt", "exif:GPSLatitude\0" <> "42,41.5N"),
        chunk("iTXt", "exif:GPSLatitude\0\0\0\0\0" <> "42,41.5N"),
        chunk("tEXt", "Title\0Vitosha")
      ]

      with_text = IO.iodata_to_binary([start, texts, rest])
      assert {:ok, stripped} = FileMetadata.strip(with_text, [:gps])
      refute stripped =~ "42,41.5N"
      refute stripped =~ "zTXt"
      # Of the XMP, the first is left.
      assert length(String.split(stripped, "XML:com.adobe.xmp")) == 2
      assert stripped =~ ~s(b:c="d")
      assert stripped =~ "Vitosha"
      assert checksums_right?(stripped)
      assert same_picture?(stripped, png)

      assert {:ok, stripped} = FileMetadata.strip(with_text, @all)
      refute stripped =~ "Vitosha"
      assert same_picture?(stripped, png)
    end
  end

  describe "what follows the picture of a JPEG" do
    setup do
      %{gain_map: with_segments([{0xE1, ["Exif\0\0", tiff(:big)]}])}
    end

    test "a further image is cleaned by :gps, in place", %{gain_map: gain_map} do
      jpeg = plain_jpeg() <> <<0, 0>> <> gain_map
      assert {:ok, stripped} = FileMetadata.strip(jpeg, [:gps])

      refute stripped =~ @position_big
      assert stripped =~ "Apple Camera"
      assert byte_size(stripped) == byte_size(jpeg)
    end

    test "goes with :editor_meta, as a preview shows what an editor cut off" do
      jpeg = with_segments([{0xE2, "MPF\0index"}]) <> with_segments([{0xFE, "preview"}])
      assert FileMetadata.strip(jpeg, [:editor_meta]) == {:ok, plain_jpeg()}
    end

    test "is found after much space, which is quick to skip", %{gain_map: gain_map} do
      jpeg = plain_jpeg() <> :binary.copy(<<0>>, 20_000_000) <> gain_map
      assert {:ok, stripped} = FileMetadata.strip(jpeg, [:gps])
      refute stripped =~ @position_big
      assert byte_size(stripped) == byte_size(jpeg)
    end

    test "the video of a motion photo goes, as it has a position too" do
      jpeg = plain_jpeg() <> <<0, 0, 0, 24, "ftypmp42", "©xyz+42.69+23.32/">>
      assert FileMetadata.strip(jpeg, [:gps]) == {:ok, plain_jpeg()}
    end
  end

  # A small picture after the photo, and numbers that say how much brighter it
  # makes the photo. Google's and Apple's readers find it by the index.
  describe "an HDR photo" do
    @xmp "http://ns.adobe.com/xap/1.0/\0"
    @iso "urn:iso:std:iso:ts:21496:-1\0"
    @apple_image "urn:com:apple:photo:2020:aux:hdrgainmap"

    @adobe ~s(<rdf:Description dc:title="Vitosha" hdrgm:Version="1.0" ) <>
             ~s(hdrgm:GainMapMax="2.3" hdrgm:BaseRenditionIsHDR="False" xmpMM:DocumentID="1f"/>)
    @apple ~s(<rdf:Description dc:title="Vitosha"><apdi:AuxiliaryImageType>#{@apple_image}) <>
             "</apdi:AuxiliaryImageType><apdi:StoredFormat>1278226488</apdi:StoredFormat>" <>
             "<HDRGainMap:HDRGainMapVersion>65536</HDRGainMap:HDRGainMapVersion></rdf:Description>"

    # Two versions, for one color, and seven fractions.
    @numbers <<0::32, 0x40, 1::size(56 * 8)>>

    @private ~r/Vitosha|DocumentID|Apple Camera|SERIAL/

    test "keeps its gain map and the numbers for it, whatever goes" do
      exif = {0xE1, ["Exif\0\0", tiff(:big)]}

      for endian <- [:big, :little],
          {numbers, in_xmp} <- [
            {{0xE1, @xmp <> @adobe}, ~w(hdrgm:Version="1.0" hdrgm:GainMapMax="2.3")},
            {{0xE2, @iso <> @numbers}, [@iso <> @numbers]},
            {{0xE1, @xmp <> @apple}, [@apple_image, "Version", "65536", "StoredFormat"]}
          ],
          parts <- [@all, [:gps], [:exif], [:editor_meta], [:gps, :editor_meta]] do
        jpeg = hdr_photo([exif], [exif, numbers, {0xFE, "Vitosha"}], endian)
        stripped = stripped(jpeg, parts)

        assert {picture, gain_map} = indexed(stripped)
        for number <- in_xmp, do: assert(gain_map =~ number)
        if :gps in parts or :exif in parts, do: refute(stripped =~ @position_big)
        if :editor_meta in parts and :exif in parts, do: refute(stripped =~ @private)
        assert same_picture?(picture, plain_jpeg())
        assert same_picture?(gain_map, plain_jpeg())
        assert FileMetadata.strip(stripped, parts) == :unchanged
      end
    end

    test "keeps three numbers, for red, green and blue" do
      xmp =
        ~s(<rdf:Description hdrgm:Version="1.0"><hdrgm:GainMapMax><rdf:Seq>) <>
          "<rdf:li>2.1</rdf:li> <rdf:li>2.2</rdf:li>\n<rdf:li> 2.3 </rdf:li></rdf:Seq>" <>
          "</hdrgm:GainMapMax><hdrgm:Gamma>from Vitosha</hdrgm:Gamma></rdf:Description>"

      stripped = [] |> hdr_photo([{0xE1, @xmp <> xmp}]) |> stripped(@all)

      assert stripped =~
               "<hdrgm:GainMapMax><rdf:Seq><rdf:li>2.1</rdf:li><rdf:li>2.2</rdf:li>" <>
                 "<rdf:li>2.3</rdf:li></rdf:Seq></hdrgm:GainMapMax>"

      refute stripped =~ "Gamma"
      refute stripped =~ @private
    end

    test "says the size its gain map has now" do
      gain_map = [{0xE1, @xmp <> @adobe}, {0xFE, "Vitosha"}]

      in_picture =
        ~s(<rdf:Description dc:title="Vitosha" hdrgm:Version="1.0"><Container:Directory>) <>
          ~s(<Container:Item Item:Semantic="GainMap" Item:Length="1"/>) <>
          ~s(<Container:Item Item:Semantic="MotionPhoto" Item:Length="24"/></Container:Directory>)

      jpeg = hdr_photo([{0xE1, @xmp <> in_picture}], gain_map)
      stripped = stripped(jpeg <> <<24::32, "ftypmp42", "©xyz+42.69+23.32/">>, @all)

      {picture, gain_map} = indexed(stripped)
      assert stripped == picture <> gain_map
      assert [_, length] = Regex.run(~r/Item:Length="(\d+)"/, picture)
      assert String.to_integer(length) == byte_size(gain_map)
      refute stripped =~ "MotionPhoto"
      refute stripped =~ @private
    end

    test "loses its preview with :editor_meta, not its gain map" do
      gain_map = with_segments([{0xE2, @iso <> @numbers}])
      preview = with_segments([{0xE1, ["Exif\0\0", tiff(:big)]}])

      for images <- [[preview, gain_map], [gain_map, preview]] do
        jpeg = indexed_photo([], images)
        assert {picture, ^gain_map} = jpeg |> stripped([:editor_meta]) |> indexed()
        assert stripped(jpeg, [:editor_meta]) == picture <> gain_map

        # Both, at their new places.
        stripped = stripped(jpeg, [:exif])
        refute stripped =~ "Apple Camera"
        assert length(places(stripped)) == 3
        for {at, size} <- places(stripped), do: assert(jpeg?(binary_part(stripped, at, size)))
      end
    end

    # libvips, which makes the smaller sizes, finds Apple's numbers only as
    # elements, the way an iPhone writes them.
    test "from an iPhone is still an HDR photo to libvips" do
      ns =
        ~s(xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" ) <>
          ~s(xmlns:apdi="http://ns.apple.com/pixeldatainfo/1.0/" ) <>
          ~s(xmlns:HDRGainMap="http://ns.apple.com/HDRGainMap/1.0/")

      xmp = ~s(<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF #{ns}>#{@apple}</rdf:RDF></x:xmpmeta>)
      photo = hdr_photo([{0xE1, ["Exif\0\0", maker_note(6)]}], [{0xE1, @xmp <> xmp}])
      assert {:ok, "VipsForeignLoadUhdr" <> _} = Foreign.find_load_buffer(photo)

      for parts <- [@all, [:editor_meta], [:gps]] do
        stripped = stripped(photo, parts)
        assert {:ok, "VipsForeignLoadUhdr" <> _} = Foreign.find_load_buffer(stripped)
        assert FileMetadata.strip(stripped, parts) == :unchanged
      end
    end

    test "from an iPhone keeps two numbers of the maker's note, and how it is turned" do
      for {kind, photo} <- [
            jpeg: hdr_photo([{0xE1, ["Exif\0\0", maker_note(6)]}], [{0xE1, @xmp <> @apple}]),
            heic:
              heif(
                [
                  {"Exif", "", <<0::32, maker_note(6)::binary>>},
                  {"mime", "application/rdf+xml\0", String.pad_trailing(@apple, 1_000)}
                ],
                ""
              )
          ] do
        stripped = stripped(photo, @all)
        refute stripped =~ @private
        assert stripped =~ if(kind == :jpeg, do: "Version>65536</", else: ~s(Version="65536"))

        assert [
                 _,
                 <<1::16, "MM", 2::16, 0x21::16, 10::16, 1::32, 44::32, 0x30::16, 10::16, 1::32,
                   52::32, 0::32, 3::32, 4::32, 5::32, 6::32, _::binary>>
               ] =
                 String.split(stripped, "Apple iOS\0")

        if kind == :jpeg do
          {:ok, image} = VipsImage.new_from_buffer(stripped)
          assert VipsImage.header_value(image, "orientation") == {:ok, 6}
        end

        assert FileMetadata.strip(stripped, @all) == :unchanged
      end

      # Without the gain map, nothing needs them.
      jpeg = with_segments([{0xE1, ["Exif\0\0", maker_note(1)]}])
      assert FileMetadata.strip(jpeg, @all) == {:ok, plain_jpeg()}
    end

    test "keeps nothing but numbers in ISO's block" do
      place = "Vitosha 42.6977,23.3219"

      for {block, left} <- [
            {place, nil},
            {<<0::32>> <> place, nil},
            {@numbers <> place, @numbers},
            {<<0::32, 0xC0, 1::size(136 * 8)>> <> place, <<0::32, 0xC0, 1::size(136 * 8)>>},
            {<<0::32, 0x08, 1::size(32 * 8)>> <> place, <<0::32, 0x08, 1::size(32 * 8)>>}
          ] do
        segments = [{0xE2, @iso <> block}, {0xE2, @iso <> @numbers <> place}]
        stripped = segments |> hdr_photo(segments) |> stripped(@all)

        refute stripped =~ place
        assert length(String.split(stripped, @iso)) == 3
        # In the picture and in the gain map.
        if left, do: assert(length(String.split(stripped, @iso <> left <> <<0xFF>>)) == 3)
        assert FileMetadata.strip(stripped, @all) == :unchanged
      end
    end

    test "keeps the numbers of both kinds, the first of each" do
      both = String.replace(@adobe, "/>", ">" <> @apple <> "</rdf:Description>")
      exif = {0xE1, ["Exif\0\0", maker_note(1)]}
      again = {0xE1, @xmp <> String.replace(both, "2.3", "9.9")}
      jpeg = hdr_photo([exif], [{0xE1, @xmp <> both}, again])
      stripped = stripped(jpeg, @all)

      for kept <- [~s(GainMapMax="2.3"), "HDRGainMapVersion>65536</", "Apple iOS\0"],
          do: assert(stripped =~ kept)

      refute stripped =~ "9.9"
      assert FileMetadata.strip(stripped, @all) == :unchanged
    end

    test "isn't one whose further image only mentions a gain map" do
      gain_map = with_segments([{0xE2, @iso <> @numbers}])

      for mention <- ["about hdrgm: and HDRGainMap:", ~s(hdrgm:Version="1.0"), ~s(hdrgm:Foo="1")] do
        preview = with_segments([{0xE1, @xmp <> mention}])
        stripped = stripped(indexed_photo([], [preview, gain_map]), @all)
        assert {_picture, ^gain_map} = indexed(stripped)
        assert stripped(plain_jpeg() <> preview, @all) == plain_jpeg()
      end
    end

    test "keeps its numbers when their XMP has a position that can't be cut out" do
      xmp = {0xE1, @xmp <> @adobe <> "<georss:point>42.69 23.32</georss:point>"}

      for jpeg <- [hdr_photo([], [xmp]), hdr_photo([xmp], [xmp])] do
        stripped = stripped(jpeg, [:gps])
        refute stripped =~ "42.69"
        assert {_picture, gain_map} = indexed(stripped)
        assert gain_map =~ ~s(GainMapMax="2.3")
        assert FileMetadata.strip(stripped, [:gps]) == :unchanged
      end

      {"mime", type, data} = {"mime", "application/rdf+xml\0", elem(xmp, 1)}
      heic = heif([{"mime", type, String.pad_trailing(data, 1_000)}], "")
      assert stripped(heic, [:gps]) =~ ~s(GainMapMax="2.3")
      refute stripped(heic, [:gps]) =~ "42.69"
    end

    test "in a HEIC with short XMP keeps its numbers" do
      xmp =
        ~s(<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description ) <>
          ~s(xmlns:HDRGainMap="http://ns.apple.com/HDRGainMap/1.0/" rdf:about="" ) <>
          ~s(HDRGainMap:HDRGainMapVersion="65536" HDRGainMap:HDRGainMapHeadroom="3.5"/></rdf:RDF>)

      exif = {"Exif", "", <<0::32, maker_note(6)::binary>>}
      heic = heif([exif, {"mime", "application/rdf+xml\0", xmp <> "           "}], "")

      for parts <- [@all, [:exif], [:editor_meta]] do
        stripped = stripped(heic, parts)
        assert stripped =~ ~s( HDRGainMap:HDRGainMapHeadroom="3.5")
        assert stripped =~ "Apple iOS\0"
        assert FileMetadata.strip(stripped, parts) == :unchanged
      end
    end

    # A HEIC's XMP can't grow, and elements are longer.
    test "in a HEIC with short elements keeps its numbers" do
      xmp =
        ~s(<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description ) <>
          ~s(xmlns:HDRGainMap="http://ns.apple.com/HDRGainMap/1.0/">) <>
          "<HDRGainMap:HDRGainMapVersion>65536</HDRGainMap:HDRGainMapVersion>" <>
          "</rdf:Description></rdf:RDF>"

      exif = {"Exif", "", <<0::32, maker_note(6)::binary>>}
      heic = heif([exif, {"mime", "application/rdf+xml\0", xmp}], "")

      stripped = stripped(heic, @all)
      assert stripped =~ ~s(HDRGainMapVersion="65536")
      assert FileMetadata.strip(stripped, @all) == :unchanged
    end

    test "says the new size of an image that lost its EXIF" do
      images = [with_segments([{0xE1, ["Exif\0\0", tiff(:big)]}, {0xE1, @xmp <> @adobe}])]
      size = byte_size(hd(images))

      for length <- [~s(Item:Length="#{size}"), "<Item:Length>#{size}</Item:Length>"] do
        stripped = [{0xE1, @xmp <> length}] |> indexed_photo(images) |> stripped([:exif])
        {picture, gain_map} = indexed(stripped)
        assert byte_size(gain_map) < size
        assert picture =~ String.replace(length, "#{size}", "#{byte_size(gain_map)}")
      end

      # The position can't be cut out, so the numbers are written again.
      primary = {0xE1, @xmp <> @adobe <> "<georss:point>42.69 23.32</georss:point>"}
      preview = with_segments([{0xFE, "a preview"}])
      stripped = [primary] |> indexed_photo([preview | images]) |> stripped([:gps])
      assert stripped =~ ~s(Semantic="GainMap" Item:Mime="image/jpeg" Item:Length="#{size}")
      refute [primary] |> indexed_photo([preview]) |> stripped([:gps]) =~ "GainMap\""
    end

    test "with an index in each of its images, as in 3D photos, is cleaned" do
      exif = {0xE1, ["Exif\0\0", tiff(:big)]}
      own = {0xE2, "MPF\0an index of its own"}

      for more <- [[], [{0xE2, @iso <> @numbers}]],
          parts <- [@all, [:gps], [:exif], [:editor_meta]] do
        jpeg = hdr_photo([exif], [exif, own | more])
        assert {:ok, stripped} = FileMetadata.strip(jpeg, parts)
        if :editor_meta not in parts or more != [], do: assert({_, _} = indexed(stripped))
        if parts != [:editor_meta], do: refute(stripped =~ @position_big)
        assert FileMetadata.strip(stripped, parts) == :unchanged
      end
    end

    test "has no index left of an image that is dropped" do
      gain_map = with_segments([{0xE2, @iso <> @numbers}])
      jpeg = indexed_photo([], [gain_map, <<1>> <> gain_map])
      assert {_picture, ^gain_map} = jpeg |> stripped([:gps]) |> indexed()

      # The index has only the dropped one.
      dropped = hdr_photo([], [{0xE2, @iso <> @numbers}])
      {start, _} = split(dropped, byte_size(dropped) - byte_size(gain_map))
      stripped = stripped(start <> <<1>> <> gain_map, [:gps])
      assert places(stripped) == [{0, byte_size(stripped)}]
    end

    test "with a damaged index or note is still cleaned" do
      :rand.seed(:exsss, {7, 8, 9})
      exif = {0xE1, ["Exif\0\0", maker_note(6)]}
      jpeg = hdr_photo([exif], [exif, {0xE1, @xmp <> @apple}, {0xE1, @xmp <> @adobe}])
      picture = byte_size(jpeg) - byte_size(plain_jpeg()) - 700

      for _ <- 1..2_000, parts <- [@all, [:exif]] do
        at = 1 + Enum.random([:rand.uniform(450), picture + :rand.uniform(690)])
        <<before::binary-size(^at), _, rest::binary>> = jpeg
        damaged = <<before::binary, Enum.random([0, 1, 0x7F, 0xFF]), rest::binary>>

        case FileMetadata.strip(damaged, parts) do
          {:ok, stripped} -> assert FileMetadata.strip(stripped, parts) == :unchanged
          other -> assert other in [:unchanged, {:error, :malformed}]
        end
      end
    end

    test "with XMP made to be slow is cleaned in time" do
      for tag <- ["<hdrgm:Gamma>", "hdrgm:Gamma  = ", "<HDRGainMap:HDRGainMapVersion> "] do
        xmp = {0xE1, @xmp <> :binary.copy(tag, div(60_000, byte_size(tag)))}
        jpeg = hdr_photo([], List.duplicate(xmp, 200))
        {time, _stripped} = :timer.tc(fn -> stripped(jpeg, @all) end)
        assert time < 2_000_000
      end
    end
  end

  test "Photoshop's megabytes of XMP go, and an Adobe marker the colors need stays" do
    extension = ["http://ns.adobe.com/xmp/extension/\0", String.duplicate("A", 40)]
    ancestors = :binary.copy("<rdf:li>xmp.did:0123</rdf:li>", 2_000)
    adobe = {0xEE, "Adobe" <> <<100::16, 0::16, 0::16, 1>>}

    jpeg =
      with_segments(
        [adobe, {0xED, "Photoshop 3.0\0" <> "8BIM"}, {0xFE, "a comment"}] ++
          for(_ <- 1..30, do: {0xE1, [extension, ancestors]})
      )

    assert byte_size(jpeg) > 1_700_000
    assert FileMetadata.strip(jpeg, @all) == {:ok, with_segments([adobe])}
  end

  test "a position in any other segment of a JPEG goes with :gps" do
    for data <- [
          ~s(Photoshop 3.0\0 <a exif:GPSLatitude="42,41.5N"/>),
          "Photoshop 3.0\0" <> <<"8BIM", 0x0422::16, 0, 0>> <> tiff(:big),
          "GPSLatitude=42"
        ],
        marker <- [0xED, 0xFE, 0xE4] do
      assert FileMetadata.strip(with_segments([{marker, data}]), [:gps]) == {:ok, plain_jpeg()}
    end

    jpeg = with_segments([{0xED, "Photoshop 3.0\0a city"}, {0xFE, "a comment"}])
    for parts <- [[:gps], [:exif]], do: assert(FileMetadata.strip(jpeg, parts) == :unchanged)

    # EXIF within Photoshop's blocks.
    exif = {0xED, "Photoshop 3.0\0" <> <<"8BIM", 0x0422::16, 0, 0>> <> tiff(:big)}
    assert FileMetadata.strip(with_segments([exif]), [:exif]) == {:ok, plain_jpeg()}

    # Cut in two, in the EXIF and in the name of its block.
    for at <- [40, 3], parts <- [[:gps], [:exif]] do
      {start, rest} = split(<<"8BIM", 0x0422::16, 0, 0>> <> tiff(:big), at)
      jpeg = with_segments(for part <- [start, rest], do: {0xED, "Photoshop 3.0\0" <> part})
      assert FileMetadata.strip(jpeg, parts) == {:ok, plain_jpeg()}
    end
  end

  test "the second EXIF in a JPEG goes, which nobody reads" do
    exif = {0xE1, ["Exif\0\0", tiff(:big)]}
    jpeg = with_segments([exif, {0xE1, ["Exif\0\0", tiff(:little)]}])
    assert stripped(jpeg, [:gps]) == stripped(with_segments([exif]), [:gps])
  end

  test "a damaged picture loses none of its bytes" do
    photo = stripped(read(create_photo_with_profile()), @all)
    {scan, 2} = :binary.match(photo, <<0xFF, 0xDA>>)
    scope = {scan, byte_size(photo) - scan}
    places = :binary.matches(photo, <<0xFF, 0>>, scope: scope)
    assert length(places) > 20

    <<0xFF, 0xD8, rest::binary>> = photo
    comment = <<0xFF, 0xFE, 9::16, "comment">>

    for {at, 2} <- Enum.take_every(places, 10), byte <- [0x02, 0xC4, 0xDA, 0xE5, 0xFE] do
      damage = fn <<before::binary-size(^at - 2), 0xFF, 0, rest::binary>> ->
        <<before::binary, 0xFF, byte, rest::binary>>
      end

      damaged = damage.(rest)

      assert FileMetadata.strip(<<0xFF, 0xD8, comment::binary, damaged::binary>>, @all) ==
               {:ok, <<0xFF, 0xD8, damaged::binary>>}
    end
  end

  test "EXIF after the start of a JPEG's picture goes, whatever follows it" do
    size = byte_size(plain_jpeg()) - 2
    <<picture::binary-size(^size), 0xFF, 0xD9>> = plain_jpeg()
    exif = ["Exif\0\0", tiff(:big)]
    segment = IO.iodata_to_binary([0xFF, 0xE1, <<IO.iodata_length(exif) + 2::16>>, exif])

    for rest <- [<<0xFF, 0xD9>>, <<0xFF, 0x01, 0xFF, 0xD9>>, <<0, 0xFF, 0xD9>>, <<>>],
        do: assert(stripped(picture <> segment <> rest, @all) == picture <> rest)

    # Bytes to fill up before it, which could become part of what follows.
    <<0xFF, unmarked::binary>> = segment
    stripped = stripped(picture <> <<0xFF, 0xFF>> <> segment <> unmarked <> <<0xFF, 0xD9>>, @all)
    assert FileMetadata.strip(stripped, @all) == :unchanged

    # Cut off within it.
    cut = binary_part(segment, 0, 60)
    assert stripped(picture <> cut, @all) == picture
  end

  test "the video of a motion photo goes from a damaged picture too" do
    video = <<24::32, "ftypmp42", 0::32, "isommp42", "©xyz+42.69+23.32/">>
    photo = stripped(read(create_photo_with_profile()), @all)
    size = byte_size(photo) - 2
    <<cut::binary-size(^size), 0xFF, 0xD9>> = photo

    {at, 2} = photo |> :binary.matches(<<0xFF, 0>>) |> List.last()
    <<before::binary-size(^at), 0xFF, 0, rest::binary>> = photo

    for damaged <- [cut, <<before::binary, 0xFF, 0xDA, rest::binary>>],
        parts <- [@all, [:gps]],
        do: assert(FileMetadata.strip(damaged <> video, parts) == {:ok, damaged})
  end

  test "a comment between the scans of a JPEG goes" do
    size = byte_size(plain_jpeg()) - 2
    <<picture::binary-size(^size), 0xFF, 0xD9>> = plain_jpeg()
    jpeg = <<picture::binary, 0xFF, 0xFE, 9::16, "comment", 0xFF, 0xD9>>
    assert FileMetadata.strip(jpeg, @all) == {:ok, plain_jpeg()}
  end

  test "stray bytes in a JPEG, which readers skip, are skipped" do
    <<0xFF, 0xD8, rest::binary>> = with_segments([{0xE1, ["Exif\0\0", tiff(:big)]}])

    assert FileMetadata.strip(<<0xFF, 0xD8, 0, 1, 2, rest::binary>>, @all) ==
             {:ok, plain_jpeg()}
  end

  test "the thumbnail in a JPEG's first segment goes" do
    header = <<"JFIF\0", 1, 2, 0, 72::16, 72::16>>
    jpeg = with_segments([{0xE0, [header, 2, 1, "sixby!"]}])

    assert FileMetadata.strip(jpeg, [:editor_meta]) ==
             {:ok, with_segments([{0xE0, [header, 0, 0]}])}
  end

  test "content credentials with a position go with :gps" do
    for {data, left} <- [{~s({"exif:GPSLatitude": "42,41"}), 0}, {"c2pa.actions", 1}] do
      jpeg = with_segments([{0xEB, data}])
      stripped = stripped(jpeg, [:gps])
      assert length(String.split(stripped, data)) - 1 == left

      {start, rest} = split(read(create_temp_image(format: :png)), 33)
      png = IO.iodata_to_binary([start, chunk("caBX", data), rest])
      assert length(String.split(stripped(png, [:gps]), data)) - 1 == left
    end
  end

  test "a PNG cut off in or after its picture is still cleaned" do
    {start, rest} = split(stripped(read(create_temp_image(format: :png)), @all), 33)
    text = IO.iodata_to_binary(chunk("tEXt", "Title\0Vitosha"))

    # The last chunk is 12 bytes.
    for cut <- [12, 6, 20] do
      rest = binary_part(rest, 0, byte_size(rest) - cut)
      stripped = stripped(start <> text <> rest, @all)
      refute stripped =~ "Vitosha"
      assert String.starts_with?(start <> rest, stripped)
      assert byte_size(stripped) >= byte_size(start <> rest) - 12
    end
  end

  test "a JPEG cut off in its picture is still cleaned" do
    jpeg = with_segments([{0xE1, ["Exif\0\0", tiff(:big)]}])
    cut = binary_part(jpeg, 0, byte_size(jpeg) - 20)

    assert {:ok, stripped} = FileMetadata.strip(cut, @all)
    assert stripped == binary_part(plain_jpeg(), 0, byte_size(plain_jpeg()) - 20)
  end

  test "a file made to be slow or to fill the memory is refused in time" do
    empty_segments = :binary.copy(<<0xFF, 0xE0, 2::16>>, 1_000_000)
    images = :binary.copy(<<0xFF, 0xD8, 0xFF, 0xD9>>, 1_000_000)
    entries = :binary.copy(<<0x8825::16, 4::16, 1::32, 8::32>>, 60_000)
    exif = <<"MM", 42::16, 8::32, 60_000::16, entries::binary>>

    {start, rest} = split(read(create_temp_image(format: :png)), 33)
    png = IO.iodata_to_binary([start, chunk("eXIf", exif), rest])

    # After its first box, of 36 bytes.
    {start, rest} = split(photo(:heic), 36)

    # Each as long as the text of one chunk may be, and longer in total.
    zeros = chunk("zTXt", "Comment\0\0" <> :zlib.compress(:binary.copy(<<0>>, 9_000_000)))
    {png_start, png_rest} = split(read(create_temp_image(format: :png)), 33)
    texts = IO.iodata_to_binary([png_start, List.duplicate(zeros, 500), png_rest])

    {time, results} =
      :timer.tc(fn ->
        for parts <- [@all, [:gps]],
            file <- [
              <<0xFF, 0xD8, empty_segments::binary>>,
              plain_jpeg() <> images,
              png,
              start <> :binary.copy(<<8::32, "free">>, 500_000) <> rest
            ],
            do: FileMetadata.strip(file, parts)
      end)

    assert Enum.count(results, &(&1 == {:error, :malformed})) == 4
    {text_time, {:ok, _}} = :timer.tc(fn -> FileMetadata.strip(texts, [:gps]) end)
    assert text_time < 2_000_000

    # A marker may come after any number of these.
    <<0xFF, 0xD8, rest::binary>> = plain_jpeg()
    filled = <<0xFF, 0xD8, :binary.copy(<<0xFF>>, 20_000_000)::binary, rest::binary>>
    {fill_time, result} = :timer.tc(fn -> FileMetadata.strip(filled, @all) end)
    assert result == {:ok, plain_jpeg()}
    assert fill_time < 2_000_000
    assert time < 5_000_000
  end

  test "other formats aren't supported" do
    for content <- ["GIF89a", "<svg/>", "II*\0", "", "%PDF", <<8::32, "ftyp">>],
        do: assert(FileMetadata.strip(content, @all) == {:error, :unsupported})
  end

  test "damage never takes more memory than the file does" do
    :rand.seed(:exsss, {4, 5, 6})

    for format <- [:jpg, :png, :webp, :heic], content = photo(format), _ <- 1..150 do
      damaged =
        Enum.reduce(1..3, content, fn _, content ->
          at = :rand.uniform(min(byte_size(content), 1_500)) - 1
          <<before::binary-size(^at), _, rest::binary>> = content
          <<before::binary, Enum.random([0xFF, 0x7F, 0, 1]), rest::binary>>
        end)

      assert modest?(damaged, [:gps])
    end
  end

  test "a file of one byte millions of times takes little memory too" do
    png = fn chunk ->
      {start, rest} = split(read(create_temp_image(format: :png)), 33)
      IO.iodata_to_binary([start, chunk, rest])
    end

    for byte <- [<<0>>, " ", "\n", ":", "<", <<0xFF>>] do
      many = :binary.copy(byte, 4_000_000)
      infe = box("infe", <<2, 0::24, 1::16, 0::16, "mime", many::binary>>)
      meta = box("meta", <<0::32>> <> box("iinf", <<0::32, 1::16, infe::binary>>))
      <<"RIFF", _::32, body::binary>> = read(create_animated_image(:webp))
      webp = body <> "XMP " <> <<byte_size(many)::32-little>> <> many

      for file <- [
            png.(chunk("iTXt", "XML:com.adobe.xmp\0\0\0\0\0" <> many)),
            png.(chunk("tEXt", "Raw profile type xmp\0\nxmp\n 1\n" <> many)),
            png.(chunk("tEXt", many)),
            <<"RIFF", byte_size(webp)::32-little, webp::binary>>,
            box("ftyp", "heic\0\0\0\0heic") <> meta,
            box("ftyp", "heic\0\0\0\0" <> many) <> meta,
            plain_jpeg() <> many,
            <<0xFF, 0xD8, many::binary, 0xFF, 0xD9>>
          ],
          parts <- [@all, [:gps]],
          do: assert(modest?(file, parts), "#{inspect(byte)} in #{inspect(file, limit: 12)}")
    end
  end

  # Whether a process with 64 MB, large binaries included, can do it.
  defp modest?(content, parts) do
    size = %{size: 8_000_000, kill: true, error_logger: false, include_shared_binaries: true}
    strip = fn -> FileMetadata.strip(content, parts) end
    {pid, ref} = :erlang.spawn_opt(strip, [:monitor, max_heap_size: size])
    assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 5_000
    reason == :normal
  end

  # -- Files -------------------------------------------------------------------

  defp photo(:heic), do: File.read!(@heic)
  defp photo(format), do: read(create_phone_photo(format: format))

  defp read(path) do
    content = File.read!(path)
    File.rm!(path)
    content
  end

  defp split(binary, at),
    do: {binary_part(binary, 0, at), binary_part(binary, at, byte_size(binary) - at)}

  defp stripped(content, parts) do
    case FileMetadata.strip(content, parts) do
      {:ok, stripped} -> stripped
      :unchanged -> content
    end
  end

  defp box(type, content), do: <<byte_size(content) + 8::32, type::binary, content::binary>>

  # The rest of the fixture after `by` more bytes: its items' positions move
  # along.
  defp moved(rest, by) do
    {at, 4} = :binary.match(rest, "iloc")
    <<before::binary-size(^at), "iloc", 0::32, 0x44, 0x00, 3::16, rest::binary>> = rest
    <<items::binary-size(3 * 14), rest::binary>> = rest

    items =
      for <<id::32, 1::16, offset::32, size::32 <- items>>,
        into: <<>>,
        do: <<id::32, 1::16, offset + by::32, size::32>>

    <<before::binary, "iloc", 0::32, 0x44, 0x00, 3::16, items::binary, rest::binary>>
  end

  # A HEIF of a picture that can't be decoded, further items, and a title.
  defp heif(items, title) do
    items = [{"hvc1", "", "picture"} | items]
    ftyp = box("ftyp", "heic\0\0\0\0heic")

    infe =
      for {{type, more, _data}, id} <- Enum.with_index(items, 1),
          into: <<>>,
          do: box("infe", <<2, 0::24, id::16, 0::16, type::binary, "name\0", more::binary>>)

    iinf = box("iinf", <<0::32, length(items)::16, infe::binary>>)
    iprp = box("iprp", box("ipco", box("udes", <<0::32, "en\0", title::binary, 0>>)))

    iloc = fn start ->
      {places, _} = items |> Enum.with_index(1) |> Enum.map_reduce(start, &place(&1, &2, start))
      box("iloc", <<0::32, 0x44, 0x00, length(items)::16, IO.iodata_to_binary(places)::binary>>)
    end

    meta = fn start -> box("meta", <<0::32>> <> iinf <> iprp <> iloc.(start)) end
    data = for {_, _, data} when is_binary(data) <- items, into: <<>>, do: data
    ftyp <> meta.(byte_size(ftyp <> meta.(0)) + 8) <> box("mdat", data)
  end

  defp place({{_type, _more, :picture}, id}, at, start),
    do: {<<id::16, 0::16, 1::16, start::32, 7::32>>, at}

  defp place({{_type, _more, data}, id}, at, _start),
    do: {<<id::16, 0::16, 1::16, at::32, byte_size(data)::32>>, at + byte_size(data)}

  # A JPEG with nothing but tables and its picture.
  defp plain_jpeg do
    content = read(create_temp_image(format: :jpg, width: 32, height: 32))

    case FileMetadata.strip(content, @all) do
      {:ok, stripped} -> stripped
      :unchanged -> content
    end
  end

  defp with_segments(segments) do
    <<0xFF, 0xD8, rest::binary>> = plain_jpeg()

    segments =
      for {marker, payload} <- segments,
          do: [<<0xFF, marker, IO.iodata_length(payload) + 2::16>>, payload]

    IO.iodata_to_binary([<<0xFF, 0xD8>>, segments, rest])
  end

  defp hdr_photo(segments, gain_map_segments, endian \\ :big),
    do: indexed_photo(segments, [with_segments(gain_map_segments)], endian)

  # A photo followed by images, and the index that says where they are, as CIPA
  # DC-007 describes it: positions count from its own ninth byte.
  defp indexed_photo(segments, images, endian \\ :big) do
    count = length(images) + 1
    start = byte_size(with_segments(segments)) - byte_size(plain_jpeg()) + 2
    size = byte_size(with_segments(segments)) + 58 + 16 * count

    {entries, _} =
      Enum.map_reduce(images, size, fn image, at ->
        {[int(0, endian), int(byte_size(image), endian), int(at - start - 8, endian), <<0::32>>],
         at + byte_size(image)}
      end)

    tag = fn tag, type, count, value ->
      [short(tag, endian), short(type, endian), int(count, endian), value]
    end

    index = [
      if(endian == :big, do: "MM", else: "II"),
      [short(42, endian), int(8, endian), short(3, endian)],
      tag.(0xB000, 7, 4, "0100"),
      tag.(0xB001, 4, 1, int(count, endian)),
      tag.(0xB002, 7, 16 * count, int(50, endian)),
      [int(0, endian), int(0x030000, endian), int(size, endian), <<0::64>>],
      entries
    ]

    photo = with_segments(segments ++ [{0xE2, ["MPF\0", index]}])
    ^size = byte_size(photo)
    IO.iodata_to_binary([photo, images])
  end

  defp int(value, :big), do: <<value::32>>
  defp int(value, :little), do: <<value::32-little>>
  defp short(value, :big), do: <<value::16>>
  defp short(value, :little), do: <<value::16-little>>

  # {position, size} of each image the index has.
  defp places(jpeg) do
    {at, 4} = :binary.match(jpeg, "MPF\0")
    <<_::binary-size(^at + 4), order::binary-size(2), _::binary-size(48), rest::binary>> = jpeg
    endian = if order == "MM", do: :big, else: :little
    <<_::binary-size(^at + 34), count::binary-size(4), _::binary>> = jpeg
    entries = binary_part(rest, 0, 16 * :binary.decode_unsigned(count, endian))

    for <<_::32, size::binary-size(4), position::binary-size(4), _::32 <- entries>> do
      position = :binary.decode_unsigned(position, endian)
      {if(position == 0, do: 0, else: at + 4 + position), :binary.decode_unsigned(size, endian)}
    end
  end

  # The photo and its one further image, where the index says they are.
  defp indexed(jpeg) do
    assert [{0, size}, {at, gain_map_size}] = places(jpeg)
    images = {binary_part(jpeg, 0, size), binary_part(jpeg, at, gain_map_size)}
    assert jpeg?(elem(images, 0)) and jpeg?(elem(images, 1))
    images
  end

  defp jpeg?(content),
    do:
      String.starts_with?(content, <<0xFF, 0xD8>>) and String.ends_with?(content, <<0xFF, 0xD9>>)

  # EXIF of an iPhone: its orientation, and a note with the two numbers for HDR
  # and a serial number, whose positions count from the start of the note.
  defp maker_note(orientation) do
    note =
      <<"Apple iOS\0", 1::16, "MM", 3::16, 0x21::16, 10::16, 1::32, 56::32, 0x2B::16, 2::16,
        7::32, 72::32, 0x30::16, 10::16, 1::32, 64::32, 0::32, 3::32, 4::32, 5::32, 6::32,
        "SERIAL\0">>

    <<"MM", 42::16, 8::32, 2::16, 0x0112::16, 3::16, 1::32, orientation::16, 0::16, 0x8769::16,
      4::16, 1::32, 38::32, 0::32, 1::16, 0x927C::16, 7::16, byte_size(note)::32, 56::32, 0::32,
      note::binary>>
  end

  defp chunk(type, data),
    do: [<<IO.iodata_length(data)::32>>, type, data, <<:erlang.crc32([type, data])::32>>]

  defp checksums_right?(<<_signature::binary-size(8), rest::binary>>), do: chunks_right?(rest)

  defp chunks_right?(<<size::32, chunk::binary-size(size + 4), crc::32, rest::binary>>),
    do: :erlang.crc32(chunk) == crc and chunks_right?(rest)

  defp chunks_right?(rest), do: rest == ""

  # As ImageMagick writes one: 36 bytes to a line.
  defp raw_profile(name, profile) do
    hex = profile |> Base.encode16(case: :lower) |> String.replace(~r/.{72}/, "\\0\n")
    size = String.pad_leading("#{byte_size(profile)}", 8)
    text = :zlib.compress("\n#{name}\n#{size}\n#{hex}\n")
    chunk("zTXt", ["Raw profile type ", name, 0, 0, text])
  end

  # With what follows it in the file.
  defp inflated(compressed) do
    zlib = :zlib.open()
    :zlib.inflateInit(zlib)
    text = zlib |> :zlib.inflate(compressed) |> IO.iodata_to_binary()
    :zlib.close(zlib)
    text
  end

  # EXIF with a camera and a position: IFD0 at 8 (Make, GPS), its value at 38,
  # and the GPS table at 51 with its value after it.
  defp tiff(:big) do
    <<"MM", 42::16, 8::32, 2::16, 0x010F::16, 2::16, 13::32, 38::32, 0x8825::16, 4::16, 1::32,
      51::32, 0::32, "Apple Camera\0", 1::16, 2::16, 5::16, 3::32, 69::32, 0::32,
      @position_big::binary>>
  end

  defp tiff(:little) do
    <<"II", 42::16-little, 8::32-little, 2::16-little, 0x010F::16-little, 2::16-little,
      13::32-little, 38::32-little, 0x8825::16-little, 4::16-little, 1::32-little, 51::32-little,
      0::32, "Apple Camera\0", 1::16-little, 2::16-little, 5::16-little, 3::32-little,
      69::32-little, 0::32, @position_little::binary>>
  end

  defp fields(content) do
    {:ok, image} = VipsImage.new_from_buffer(content)
    {:ok, fields} = VipsImage.header_field_names(image)
    fields
  end

  defp gps_fields(content), do: Enum.filter(fields(content), &(&1 =~ "GPS"))

  # libvips may be built without a HEIC decoder; its picture's bytes are then
  # compared as they are in the file.
  defp same_picture?(one, other) do
    case {pixels(one), pixels(other)} do
      {{:ok, one}, {:ok, other}} -> one == other
      _ -> media_data(one) == media_data(other)
    end
  end

  defp pixels(content) do
    {:ok, image} = VipsImage.new_from_buffer(content)
    VipsImage.write_to_binary(image)
  end

  # The end of the file, after the EXIF and the XMP.
  defp media_data(content), do: binary_part(content, byte_size(content) - 200, 200)
end
