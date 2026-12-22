defmodule PhxMediaLibrary.DirectUploadImageTest do
  # Images uploaded straight to storage get what other uploads get: the size
  # checks, metadata, and a background job for the files made from them.
  use PhxMediaLibrary.DataCase, async: false

  import ExUnit.CaptureLog
  import PhxMediaLibrary.Fixtures

  alias PhxMediaLibrary.{
    Config,
    Conversions,
    Media,
    RecordingAsyncProcessor,
    ResponsiveImages,
    StorageWrapper
  }

  defmodule Album do
    use Ecto.Schema
    use PhxMediaLibrary.HasMedia

    @primary_key {:id, :binary_id, autogenerate: true}
    schema "direct_upload_albums" do
      has_media()
    end

    # No conversions, so only the settings below give a job work.
    def media_collections do
      [
        collection(:sized, min_width: 100),
        collection(:tiny, max_pixels: 100),
        collection(:placeholders, placeholder: :color),
        collection(:webp, webp: true, placeholder: false),
        collection(:avif, avif: true, placeholder: false),
        collection(:avif_and_placeholder, avif: true, placeholder: :color),
        collection(:variants, responsive: [widths: [40]], placeholder: false),
        collection(:plain, placeholder: false)
      ]
    end
  end

  # Storage that has the object but fails to read it.
  defmodule UnreadableStorage do
    @behaviour PhxMediaLibrary.Storage
    alias PhxMediaLibrary.Storage.Memory

    defdelegate put(path, content, opts), to: Memory
    defdelegate delete(path, opts), to: Memory
    defdelegate exists?(path, opts), to: Memory
    defdelegate url(path, opts), to: Memory
    def get(_path, _opts), do: {:error, :timeout}

    def stat(path, _header_bytes, opts) do
      with {:ok, content} <- Memory.get(path, opts),
           do: {:ok, %{size: byte_size(content), header: content}}
    end
  end

  @moduletag :db

  setup do
    previous =
      for key <- [:model_registry, :disks, :async_processor, :responsive_images, :image_processor],
          do: {key, Application.fetch_env(:phx_media_library, key)}

    Application.put_env(:phx_media_library, :model_registry, %{"direct_upload_albums" => Album})

    Application.put_env(
      :phx_media_library,
      :disks,
      Application.get_env(:phx_media_library, :disks) ++
        [unreadable: [adapter: UnreadableStorage, base_url: "/unreadable"]]
    )

    png = create_temp_image(format: :png, width: 80, height: 60)

    on_exit(fn ->
      File.rm(png)

      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:phx_media_library, key, value)
          :error -> Application.delete_env(:phx_media_library, key)
        end
      end
    end)

    %{album: %Album{id: Ecto.UUID.generate()}, png: File.read!(png), path: png}
  end

  defp stored(album, content, name) do
    key = "direct_upload_albums/#{album.id}/#{Ecto.UUID.generate()}/#{name}"
    :ok = StorageWrapper.put(Config.storage_adapter(:memory), key, content)
    key
  end

  defp stored?(key), do: StorageWrapper.exists?(Config.storage_adapter(:memory), key)

  defp complete(album, collection, key, opts \\ []) do
    PhxMediaLibrary.complete_external_upload(
      album,
      collection,
      key,
      Keyword.merge([filename: Path.basename(key), disk: :memory], opts)
    )
  end

  test "an image outside the collection's dimensions is refused and deleted",
       %{album: album, png: png} do
    key = stored(album, png, "small.png")
    assert {:error, {:image_too_narrow, 80, 100}} = complete(album, :sized, key)
    refute stored?(key)
    assert TestRepo.all(Media) == []
  end

  test "an image with too many pixels is refused and deleted", %{album: album, png: png} do
    key = stored(album, png, "flood.png")
    assert {:error, {:image_too_large, 4_800, 100}} = complete(album, :tiny, key)
    refute stored?(key)
  end

  test "its metadata is extracted", %{album: album, png: png} do
    assert {:ok, media} = complete(album, :plain, stored(album, png, "photo.png"))
    assert %{"width" => 80, "height" => 60, "original_file_name" => "photo.png"} = media.metadata
  end

  test "a storage failure keeps the object, so completing can be retried",
       %{album: album, png: png} do
    key = stored(album, png, "photo.png")
    assert {:error, :timeout} = complete(album, :sized, key, disk: :unreadable)
    assert stored?(key)
    assert TestRepo.all(Media) == []
  end

  test "a file that isn't an image is not downloaded", %{album: album} do
    key = stored(album, "hello", "notes.txt")
    assert {:ok, _media} = complete(album, :sized, key, disk: :unreadable)
  end

  test "a job that can't read the original fails, so it can be retried",
       %{album: album, png: png} do
    record_jobs()
    {:ok, media} = complete(album, :webp, stored(album, png, "photo.png"))
    {:ok, media} = Media.save_changes(media, disk: "unreadable")

    assert {:error, :timeout} = Conversions.process(media, [])
    assert Media.processing_status(TestRepo.reload!(media)) == :failed
  end

  describe "without conversions, the job still makes" do
    test "the placeholder", %{album: album, png: png} do
      media = completed(album, :placeholders, png)
      assert get_in(media.responsive_images, ["original", "placeholder"])
    end

    test "the WebP", %{album: album, png: png} do
      assert is_binary(completed(album, :webp, png).custom_properties["webp"])
    end

    test "the AVIF", %{album: album, png: png} do
      assert is_binary(completed(album, :avif, png).custom_properties["avif"])
    end

    test "the responsive variants", %{album: album, png: png} do
      media = completed(album, :variants, png)
      assert [_ | _] = ResponsiveImages.variants(media, nil)
    end

    test "the BlurHash", %{album: album, png: png} do
      Application.put_env(:phx_media_library, :responsive_images, blurhash: true)
      assert is_binary(completed(album, :plain, png).responsive_images["blurhash"])
    end
  end

  describe "AVIF the image processor can't write" do
    setup do
      processor = PhxMediaLibrary.NoAvifImageProcessor
      Application.put_env(:phx_media_library, :image_processor, processor)
      :persistent_term.erase({PhxMediaLibrary.Avif, :unsupported_logged})
      record_jobs()
    end

    test "is no work for a job, and is logged", %{album: album, png: png} do
      key = stored(album, png, "photo.png")
      log = capture_log(fn -> send(self(), complete(album, :avif, key)) end)

      assert_received {:ok, media}
      assert Media.processing_status(media) == :done
      assert log =~ "can't write AVIF"
    end

    test "doesn't fail a job that has only a placeholder to make", %{album: album, png: png} do
      {:ok, media} = complete(album, :avif_and_placeholder, stored(album, png, "photo.png"))
      {:ok, media} = Media.save_changes(media, disk: "unreadable")
      assert :ok = Conversions.process(media, [])
    end
  end

  test "an import gets the same job", %{album: album, path: path} do
    entry = %{model: album, collection: :webp, source: path}
    assert {:ok, %{inserted: 1}} = PhxMediaLibrary.import_media([entry])
    [media] = PhxMediaLibrary.get_media(album, :webp)
    assert is_binary(media.custom_properties["webp"])
    assert Media.processing_status(media) == :done
  end

  test "with nothing to make there is no job, and the media is done at once",
       %{album: album, png: png, path: path} do
    record_jobs()
    webp = create_temp_image(format: :webp, width: 80, height: 60)
    on_exit(fn -> File.rm(webp) end)

    results = [
      complete(album, :plain, stored(album, png, "photo.png")),
      complete(album, :placeholders, stored(album, "hello", "notes.txt")),
      # Already WebP.
      complete(album, :webp, stored(album, File.read!(webp), "photo.webp")),
      # A normal upload makes its WebP itself.
      album |> PhxMediaLibrary.add(path) |> PhxMediaLibrary.to_collection(:webp)
    ]

    for {:ok, media} <- results, do: assert(Media.processing_status(media) == :done)
    assert length(for {:ok, _media} <- results, do: :ok) == 4
    refute_received {:process_async, _id, _conversions}
  end

  defp record_jobs do
    Application.put_env(:phx_media_library, :async_processor, RecordingAsyncProcessor)
    RecordingAsyncProcessor.record_to(self())
  end

  defp completed(album, collection, png) do
    {:ok, media} = complete(album, collection, stored(album, png, "photo.png"))
    media = TestRepo.reload!(media)
    assert Media.processing_status(media) == :done
    media
  end
end
