defmodule PhxMediaLibrary.RotatedPhotosTest do
  # Spec 05: phones store portrait photos sideways, with an EXIF orientation.
  use PhxMediaLibrary.DataCase, async: false

  import PhxMediaLibrary.Fixtures

  alias PhxMediaLibrary.{
    Config,
    Doctor,
    Media,
    PathGenerator,
    Pipeline,
    ResponsiveImages,
    StorageWrapper
  }

  alias Vix.Vips.Operation

  @moduletag :db

  setup do
    photo = create_phone_photo()
    on_exit(fn -> File.rm(photo) end)
    %{photo: photo, post: TestRepo.insert!(%PhxMediaLibrary.TestPost{title: "Trip"})}
  end

  for format <- [:jpg, :png, :webp] do
    test "a #{format} is measured as it is shown", %{post: post} do
      photo = create_phone_photo(format: unquote(format))
      on_exit(fn -> File.rm(photo) end)

      media = add(post, photo, :images)

      assert {media.metadata["width"], media.metadata["height"]} == {600, 800}
      assert Media.dimensions(media) == {600, 800}
    end
  end

  # Where the corner stored top left is shown.
  for {orientation, corner} <- [
        {1, :top_left},
        {2, :top_right},
        {3, :bottom_right},
        {4, :bottom_left},
        {5, :top_left},
        {6, :top_right},
        {7, :bottom_right},
        {8, :bottom_left}
      ] do
    test "orientation #{orientation} is measured and turned as it is shown", %{post: post} do
      photo = create_phone_photo(orientation: unquote(orientation))
      on_exit(fn -> File.rm(photo) end)
      media = add(post, photo, :webp_photos)
      shown = if unquote(orientation) in 5..8, do: {600, 800}, else: {800, 600}

      assert Media.dimensions(media) == shown
      webp = open(media, media.custom_properties["webp"])
      assert {Image.width(webp), Image.height(webp)} == shown
      assert blue_corner(webp) == unquote(corner)
    end
  end

  test "the WebP is upright in its pixels", %{post: post, photo: photo} do
    media = add(post, photo, :webp_photos)
    webp = open(media, media.custom_properties["webp"])

    # Without leaving it to an EXIF orientation.
    assert {Image.width(webp), Image.height(webp)} == {600, 800}
    assert upright?(webp)
  end

  test "max_dimension caps the longest side as shown", %{post: post, photo: photo} do
    media = add(post, photo, :webp_capped)

    assert Media.dimensions(media) == {75, 100}
    assert size(open(media, media.custom_properties["webp"])) == {75, 100}
  end

  for collection <- [:responsive_plain, :responsive_webp, :avif_responsive] do
    test "variants in #{collection} have the size the srcset gives", context do
      media = add(context.post, context.photo, unquote(collection))

      for format <- ResponsiveImages.formats(media, nil),
          %{"path" => path} = variant <- ResponsiveImages.variants(media, nil, format) do
        image = open(media, path)
        assert {path, size(image)} == {path, {variant["width"], variant["height"]}}
        assert upright?(image)
      end

      assert [160, 320, 600] = media |> Media.responsive_variants(nil) |> Enum.map(& &1["width"])
    end
  end

  test "dimension limits compare the size as shown", %{post: post, photo: photo} do
    # :sized allows up to 500x400; as shown, the photo is 600 wide.
    assert {:error, {:image_too_wide, 600, 500}} =
             post |> PhxMediaLibrary.add(photo) |> PhxMediaLibrary.to_collection(:sized)
  end

  test "a rebuild repairs media stored before", %{post: post, photo: photo} do
    media = add(post, photo, :responsive_webp)
    storage = Config.storage_adapter(media.disk)

    # As it was: measured lying down, with a variant wider than the photo.
    stale = String.replace(hd(ResponsiveImages.paths(media, nil)), "_160w", "_640w")
    :ok = StorageWrapper.put(storage, stale, "old variant")

    {:ok, media} =
      Media.save_changes(media,
        metadata: Map.merge(media.metadata, %{"width" => 800, "height" => 600, "mine" => 1}),
        responsive_images:
          Map.update!(
            media.responsive_images,
            "original",
            &Map.merge(&1, %{"widths" => [160, 320, 640], "width" => 800, "height" => 600})
          )
      )

    assert stale in Media.owned_paths(media)

    assert {:ok, %{failed: 0}} =
             Doctor.repair(id: media.id, rebuild: [:metadata, :webp, :conversions, :responsive])

    media = TestRepo.reload!(media)
    assert Media.dimensions(media) == {600, 800}
    assert media.metadata["original_file_name"] == Path.basename(photo)
    assert media.metadata["mine"] == 1
    assert media.responsive_images["original"]["widths"] == [160, 320]
    refute StorageWrapper.exists?(storage, stale)
    for path <- Media.owned_paths(media), do: assert(StorageWrapper.exists?(storage, path))
  end

  test "a rebuilt conversion that now has the original's shape gives up its variants", context do
    media = add(context.post, context.photo, :responsive_webp)
    storage = Config.storage_adapter(media.disk)

    stale =
      String.replace(hd(ResponsiveImages.paths(media, nil)), "_160w", "_preview_160w")

    :ok = StorageWrapper.put(storage, stale, "old variant")
    preview = media.responsive_images["preview"]
    assert preview["reuses"] == "original"

    {:ok, media} =
      Media.save_changes(media,
        responsive_images:
          Map.put(media.responsive_images, "preview", %{
            Map.delete(preview, "reuses")
            | "widths" => [160]
          })
      )

    assert stale in Media.owned_paths(media)
    assert {:ok, %{failed: 0}} = Doctor.repair(id: media.id, rebuild: [:conversions])

    assert TestRepo.reload!(media).responsive_images["preview"]["reuses"] == "original"
    refute StorageWrapper.exists?(storage, stale)
  end

  test "a rebuild corrects a capped WebP whose original is gone", context do
    media = add(context.post, context.photo, :webp_capped)
    storage = Config.storage_adapter(media.disk)
    :ok = StorageWrapper.delete(storage, PathGenerator.relative_path(media, nil))
    old = %{"webp_width" => 100, "webp_height" => 75}

    {:ok, media} =
      Media.save_changes(media, custom_properties: Map.merge(media.custom_properties, old))

    assert {:ok, %{failed: 0}} =
             Doctor.repair(id: media.id, rebuild: [:metadata, :responsive])

    media = TestRepo.reload!(media)
    assert Media.dimensions(media) == {75, 100}
    assert media.responsive_images["original"]["height"] == 100
    # Not the WebP's size: the original's can't be found out again.
    assert {media.metadata["width"], media.metadata["height"]} == {600, 800}
  end

  test "a rebuild turns the recorded size of an original that is gone", context do
    media = add(context.post, context.photo, :webp_capped)
    storage = Config.storage_adapter(media.disk)
    :ok = StorageWrapper.delete(storage, PathGenerator.relative_path(media, nil))
    old = %{"width" => 800, "height" => 600}
    {:ok, media} = Media.save_changes(media, metadata: Map.merge(media.metadata, old))

    assert {:ok, %{failed: 0}} = Doctor.repair(id: media.id, rebuild: [:metadata])

    metadata = TestRepo.reload!(media).metadata
    assert {metadata["width"], metadata["height"]} == {600, 800}
    assert metadata["exif"]["make"] == "Apple"
  end

  test "a rebuild remakes variants an upload asked for", %{post: post, photo: photo} do
    # :webp_photos has no variants of its own.
    {:ok, media} =
      post
      |> PhxMediaLibrary.add(photo)
      |> PhxMediaLibrary.with_responsive_images()
      |> PhxMediaLibrary.to_collection(:webp_photos)

    media = TestRepo.reload!(media)
    storage = Config.storage_adapter(media.disk)
    assert [%{"path" => variant} | _] = ResponsiveImages.variants(media, nil)
    :ok = StorageWrapper.put(storage, variant, "old variant")

    assert {:ok, %{failed: 0}} = Doctor.repair(id: media.id, rebuild: [:responsive])
    assert upright?(open(media, variant))
  end

  test "a rebuild remakes copies the collection no longer asks for", context do
    media = add(context.post, context.photo, :avif_photos)
    storage = Config.storage_adapter(media.disk)
    webp = Path.rootname(PathGenerator.relative_path(media, nil)) <> ".webp"

    # As a collection with everything on left it, now with everything off.
    variants = %{"widths" => [160], "width" => 800, "height" => 600, "formats" => ["webp"]}

    {:ok, media} =
      Media.save_changes(media,
        collection_name: "no_avif",
        custom_properties:
          Map.merge(media.custom_properties, %{
            "webp" => webp,
            "webp_width" => 800,
            "webp_height" => 600
          }),
        responsive_images: %{"original" => variants, "preview" => variants}
      )

    old = [webp, media.custom_properties["avif"]]
    for path <- old, do: :ok = StorageWrapper.put(storage, path, "old copy")

    assert {:ok, %{failed: 0}} =
             Doctor.repair(id: media.id, rebuild: [:metadata, :webp, :avif, :responsive])

    media = TestRepo.reload!(media)
    assert Media.dimensions(media) == {600, 800}
    for path <- old, do: assert(upright?(open(media, path)))

    for conversion <- [nil, :preview] do
      variants = ResponsiveImages.variants(media, conversion)
      assert length(variants) > 1

      for %{"width" => width, "height" => height, "path" => path} <- variants do
        image = open(media, path)
        assert size(image) == {width, height}
        assert upright?(image)
      end
    end
  end

  test "variants that can't be made leave those there are", %{post: post, photo: photo} do
    defmodule OutOfMemory do
      defdelegate open(path), to: PhxMediaLibrary.ImageProcessor.Image
      defdelegate dimensions(image), to: PhxMediaLibrary.ImageProcessor.Image
      def apply_conversion(_image, _conversion), do: {:error, :out_of_memory}
    end

    media = add(post, photo, :responsive_webp)
    storage = Config.storage_adapter(media.disk)
    processor = Application.fetch_env(:phx_media_library, :image_processor)
    Application.put_env(:phx_media_library, :image_processor, OutOfMemory)

    on_exit(fn ->
      case processor do
        {:ok, value} -> Application.put_env(:phx_media_library, :image_processor, value)
        :error -> Application.delete_env(:phx_media_library, :image_processor)
      end
    end)

    assert {:ok, %{failed: 1, failures: [%{reason: :out_of_memory}]}} =
             Doctor.repair(id: media.id, rebuild: [:responsive])

    assert TestRepo.reload!(media).responsive_images == media.responsive_images
    paths = ResponsiveImages.paths(media, nil)
    assert length(paths) == 3
    for path <- paths, do: assert(StorageWrapper.exists?(storage, path))
  end

  test "variants not written to the record yet replace nothing", %{post: post, photo: photo} do
    media = add(post, photo, :responsive_webp)
    storage = Config.storage_adapter(media.disk)
    old = String.replace(hd(ResponsiveImages.paths(media, nil)), "_160w", "_640w")
    :ok = StorageWrapper.put(storage, old, "old variant")

    original = Map.put(media.responsive_images["original"], "widths", [160, 320, 640])
    responsive = Map.put(media.responsive_images, "original", original)
    {:ok, media} = Media.save_changes(media, responsive_images: responsive)

    assert {:ok, unsaved} = Pipeline.responsive(media, write: false)
    refute old in Media.owned_paths(unsaved)
    assert StorageWrapper.exists?(storage, old)
  end

  test "a file another process has given the record since is kept", context do
    media = add(context.post, context.photo, :responsive_webp)
    storage = Config.storage_adapter(media.disk)
    wide = String.replace(hd(ResponsiveImages.paths(media, nil)), "_160w", "_640w")
    :ok = StorageWrapper.put(storage, wide, "variant")

    original = Map.put(media.responsive_images["original"], "widths", [160, 320, 640])
    responsive = Map.put(media.responsive_images, "original", original)
    {:ok, written} = Media.save_changes(media, responsive_images: responsive)

    assert :ok = Media.delete_replaced_files(written, media)
    assert StorageWrapper.exists?(storage, wide)
  end

  test "a rebuild gives the extractor a PDF, not its page", %{post: post} do
    defmodule FirstBytes do
      @behaviour PhxMediaLibrary.MetadataExtractor
      @impl true
      def extract(path, _mime, _opts),
        do: {:ok, %{"starts" => binary_part(File.read!(path), 0, 4)}}
    end

    Application.put_env(:phx_media_library, :metadata_extractor, FirstBytes)
    on_exit(fn -> Application.delete_env(:phx_media_library, :metadata_extractor) end)
    pdf = create_temp_pdf()
    on_exit(fn -> File.rm(pdf) end)

    media = add(post, pdf, :documents)
    assert media.metadata["starts"] == "%PDF"
    assert {:ok, media} = Pipeline.metadata(media)
    assert media.metadata["starts"] == "%PDF"
  end

  test "a rebuild leaves media added without metadata as it is", %{post: post, photo: photo} do
    {:ok, media} =
      post
      |> PhxMediaLibrary.add(photo)
      |> PhxMediaLibrary.without_metadata()
      |> PhxMediaLibrary.to_collection(:images)

    assert {:ok, %{failed: 0}} = Doctor.repair(id: media.id, rebuild: [:metadata])
    assert Map.keys(TestRepo.reload!(media).metadata) == ["original_file_name"]
  end

  defp add(post, path, collection) do
    {:ok, media} = post |> PhxMediaLibrary.add(path) |> PhxMediaLibrary.to_collection(collection)
    TestRepo.reload!(media)
  end

  defp open(media, path) do
    {:ok, content} = media.disk |> Config.storage_adapter() |> StorageWrapper.get(path)
    Image.from_binary!(content)
  end

  # The original's variants end with the original, which browsers turn.
  defp size(image) do
    {:ok, {upright, _}} = Image.autorotate(image)
    {Image.width(upright), Image.height(upright)}
  end

  # The blue square is top right, as in the photo as shown.
  defp upright?(image) do
    {:ok, {upright, _}} = Image.autorotate(image)
    blue_corner(upright) == :top_right
  end

  defp blue_corner(image) do
    {right, bottom} = {Image.width(image) - 3, Image.height(image) - 3}

    [corner] =
      for {name, x, y} <- [
            {:top_left, 2, 2},
            {:top_right, right, 2},
            {:bottom_right, right, bottom},
            {:bottom_left, 2, bottom}
          ],
          {:ok, [_, _, blue | _]} = Operation.getpoint(image, x, y),
          blue > 150,
          do: name

    corner
  end
end
