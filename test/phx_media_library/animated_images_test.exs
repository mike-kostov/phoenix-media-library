defmodule PhxMediaLibrary.AnimatedImagesTest do
  # Spec 05: an animated image is served animated.
  use PhxMediaLibrary.DataCase, async: false

  import PhxMediaLibrary.Fixtures

  alias PhxMediaLibrary.{
    Config,
    Doctor,
    Health,
    Media,
    PathGenerator,
    Pipeline,
    ResponsiveImages,
    StorageWrapper
  }

  @moduletag :db

  setup do
    %{post: TestRepo.insert!(%PhxMediaLibrary.TestPost{title: "Party"})}
  end

  for format <- [:gif, :webp] do
    test "an animated #{format} is served as uploaded, with still conversions", %{post: post} do
      media = add(post, animated(unquote(format)), :any_image)

      assert media.metadata["animated"] == true
      assert frames(media, PathGenerator.relative_path(media, nil)) == 3
      assert Path.extname(PhxMediaLibrary.url(media)) == ".#{unquote(format)}"
      assert Media.srcset(media) == nil
      refute media.custom_properties["webp"]
      refute media.custom_properties["avif"]
      assert frames(media, PathGenerator.relative_path(media, :thumb)) == 1
      # A GIF counts as transparent, which gets no picture for a placeholder.
      assert is_map(media.responsive_images["original"]["placeholder"])
      # Nothing is missing, and nothing the doctor would keep trying to make.
      assert Health.check(media) == []
    end
  end

  test "a still GIF or WebP is processed as before", %{post: post} do
    for format <- [:gif, :webp] do
      still = create_temp_image(format: format, width: 400, height: 300)
      on_exit(fn -> File.rm(still) end)
      media = add(post, still, :any_image)

      assert media.metadata["animated"] == false
      assert is_binary(media.custom_properties["avif"])
      assert Media.srcset(media) =~ "160w"
    end
  end

  test "keep_original: false keeps it, as nothing else has the animation", %{post: post} do
    media = add(post, animated(:gif), :any_image_dropped)

    assert frames(media, PathGenerator.relative_path(media, nil)) == 3
    assert Path.extname(PhxMediaLibrary.url(media)) == ".gif"
  end

  test "asking for variants makes none", %{post: post} do
    {:ok, media} =
      post
      |> PhxMediaLibrary.add(animated(:gif))
      |> PhxMediaLibrary.with_responsive_images()
      |> PhxMediaLibrary.to_collection(:any_image_dropped)

    assert Media.srcset(TestRepo.reload!(media)) == nil
  end

  test "it is found animated without extracted metadata", %{post: post} do
    {:ok, media} =
      post
      |> PhxMediaLibrary.add(animated(:gif))
      |> PhxMediaLibrary.without_metadata()
      |> PhxMediaLibrary.to_collection(:any_image)

    media = TestRepo.reload!(media)
    refute Map.has_key?(media.metadata, "animated")
    refute media.custom_properties["webp"]
    assert Media.srcset(media) == nil
    assert Pipeline.animated?(media)
    assert Health.check(media) == [:missing_metadata]
  end

  test "a rebuild removes the still copies made before", %{post: post} do
    media = add(post, animated(:gif), :any_image)
    storage = Config.storage_adapter(media.disk)
    original = PathGenerator.relative_path(media, nil)
    [webp, avif] = for ext <- [".webp", ".avif"], do: Path.rootname(original) <> ext

    placeholder = media.responsive_images["original"]["placeholder"]

    {:ok, media} =
      Media.save_changes(media,
        metadata: Map.delete(media.metadata, "animated"),
        custom_properties: %{
          "webp" => webp,
          "webp_width" => 400,
          "webp_height" => 300,
          "avif" => avif,
          "alt" => "Cake"
        },
        responsive_images: %{
          "original" => %{
            "widths" => [160, 320],
            "width" => 400,
            "height" => 300,
            "formats" => ["avif", "webp"],
            "placeholder" => placeholder
          }
        }
      )

    variants =
      for format <- ["avif", "webp"],
          %{"path" => path} <- ResponsiveImages.variants(media, nil, format),
          do: path

    stills = Enum.uniq([webp, avif | variants])
    assert length(stills) == 6
    for path <- stills, do: :ok = StorageWrapper.put(storage, path, "still")

    assert {:ok, %{failed: 0}} =
             Doctor.repair(
               id: media.id,
               rebuild: [:metadata, :webp, :avif, :conversions, :responsive, :placeholders]
             )

    media = TestRepo.reload!(media)
    assert Path.extname(PhxMediaLibrary.url(media)) == ".gif"
    assert media.custom_properties == %{"alt" => "Cake"}
    assert media.responsive_images["original"] == %{"placeholder" => placeholder}
    for path <- stills, do: refute(StorageWrapper.exists?(storage, path))
    assert Health.check(media) == []
  end

  test "a still WebP that is the only copy left stays", %{post: post} do
    media = with_still_webp(add(post, animated(:gif), :any_image_dropped))
    storage = Config.storage_adapter(media.disk)
    webp = media.custom_properties["webp"]
    :ok = StorageWrapper.delete(storage, PathGenerator.relative_path(media, nil))

    assert {:skip, :animated} = Pipeline.webp(media)
    Doctor.repair(id: media.id, rebuild: [:metadata, :webp])

    assert StorageWrapper.exists?(storage, webp)
    assert TestRepo.reload!(media).custom_properties["webp"] == webp
  end

  test "a still WebP made before doesn't get the original deleted", %{post: post} do
    media = with_still_webp(add(post, animated(:gif), :any_image_dropped))

    assert {:skip, :animated} = Pipeline.drop_original(media)
    assert Health.check(media) == []

    # Nor from a record of before 0.11, which doesn't say it is animated.
    {:ok, media} =
      Media.save_changes(media, metadata: Map.delete(media.metadata, "animated"))

    assert {:skip, :animated} = Pipeline.drop_original(media)
    assert Health.check(media) == []
    Doctor.repair(id: media.id)

    assert frames(media, PathGenerator.relative_path(media, nil)) == 3
  end

  test "an original that can't be read isn't deleted", %{post: post} do
    media = with_still_webp(add(post, animated(:gif), :any_image_dropped))
    storage = Config.storage_adapter(media.disk)
    original = PathGenerator.relative_path(media, nil)
    :ok = StorageWrapper.put(storage, original, "not a picture")
    {:ok, media} = Media.save_changes(media, metadata: Map.delete(media.metadata, "animated"))

    assert {:error, _} = Pipeline.drop_original(media)
    assert StorageWrapper.exists?(storage, original)
  end

  test "a processor that can't tell doesn't get the original deleted", %{post: post} do
    defmodule CannotTell do
      defdelegate open(path), to: PhxMediaLibrary.ImageProcessor.Image
    end

    media = with_still_webp(add(post, animated(:gif), :any_image_dropped))
    {:ok, media} = Media.save_changes(media, metadata: Map.delete(media.metadata, "animated"))
    processor = Application.fetch_env(:phx_media_library, :image_processor)
    Application.put_env(:phx_media_library, :image_processor, CannotTell)

    on_exit(fn ->
      case processor do
        {:ok, value} -> Application.put_env(:phx_media_library, :image_processor, value)
        :error -> Application.delete_env(:phx_media_library, :image_processor)
      end
    end)

    refute Pipeline.animated?(media)
    assert {:skip, :maybe_animated} = Pipeline.drop_original(media)
    refute :original_not_dropped in Health.check(media)
  end

  test "still copies go also when the collection no longer asks for any", %{post: post} do
    media = with_still_webp(add(post, animated(:gif), :images))
    assert Path.extname(PhxMediaLibrary.url(media)) == ".webp"

    assert {:ok, %{failed: 0}} = Doctor.repair(id: media.id, rebuild: [:metadata, :webp, :avif])

    media = TestRepo.reload!(media)
    assert Path.extname(PhxMediaLibrary.url(media)) == ".gif"
  end

  test "variants an upload asked for before go too, in either shape", %{post: post} do
    for shape <- [:entry, :bare_list] do
      media = add(post, animated(:gif), :any_image_dropped)
      storage = Config.storage_adapter(media.disk)
      path = Path.rootname(PathGenerator.relative_path(media, nil)) <> "_responsive_320.webp"
      :ok = StorageWrapper.put(storage, path, "still")
      variants = [%{"width" => 320, "height" => 240, "path" => path}]
      entry = if shape == :entry, do: %{"variants" => variants}, else: variants

      {:ok, media} =
        Media.save_changes(media, responsive_images: %{"original" => entry, "blurhash" => "x"})

      assert Media.srcset(media) =~ "320w"

      Doctor.repair(id: media.id, rebuild: [:metadata, :responsive])

      media = TestRepo.reload!(media)
      assert Media.srcset(media) == nil
      assert media.responsive_images["blurhash"] == "x"
      refute StorageWrapper.exists?(storage, path)
    end
  end

  defp with_still_webp(media) do
    webp = Path.rootname(PathGenerator.relative_path(media, nil)) <> ".webp"
    still = create_temp_image(format: :webp)
    on_exit(fn -> File.rm(still) end)
    :ok = media.disk |> Config.storage_adapter() |> StorageWrapper.put(webp, File.read!(still))

    {:ok, media} =
      Media.save_changes(media,
        custom_properties: Map.put(media.custom_properties, "webp", webp)
      )

    media
  end

  defp animated(format) do
    path = create_animated_image(format)
    on_exit(fn -> File.rm(path) end)
    path
  end

  defp add(post, path, collection) do
    {:ok, media} = post |> PhxMediaLibrary.add(path) |> PhxMediaLibrary.to_collection(collection)
    TestRepo.reload!(media)
  end

  defp frames(media, path) do
    {:ok, content} = media.disk |> Config.storage_adapter() |> StorageWrapper.get(path)
    Image.pages(Image.from_binary!(content))
  end
end
