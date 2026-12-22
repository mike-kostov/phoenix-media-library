defmodule PhxMediaLibrary.StripOriginalsTest do
  # Spec 06: the uploaded file is stored without its metadata.
  use PhxMediaLibrary.DataCase, async: false

  import ExUnit.CaptureLog
  import PhxMediaLibrary.Fixtures

  alias PhxMediaLibrary.{
    Collection,
    Config,
    Doctor,
    Media,
    Model,
    PathGenerator,
    Pipeline,
    StorageWrapper
  }

  alias Vix.Vips.Image, as: VipsImage

  # Reads, and fails to write.
  defmodule FullStorage do
    @behaviour PhxMediaLibrary.Storage
    alias PhxMediaLibrary.Storage.Memory

    def put(_path, _content, _opts), do: {:error, :enospc}
    defdelegate get(path, opts), to: Memory
    defdelegate delete(path, opts), to: Memory
    defdelegate exists?(path, opts), to: Memory
    defdelegate url(path, opts), to: Memory

    def stat(path, _header_bytes, opts) do
      with {:ok, content} <- Memory.get(path, opts),
           do: {:ok, %{size: byte_size(content), header: content}}
    end
  end

  # Stores the file, and fails to say so.
  defmodule SilentStorage do
    @behaviour PhxMediaLibrary.Storage
    alias PhxMediaLibrary.Storage.Memory

    def put(path, content, opts) do
      :ok = Memory.put(path, content, opts)
      {:error, :timeout}
    end

    defdelegate get(path, opts), to: Memory
    defdelegate stat(path, header_bytes, opts), to: FullStorage
    defdelegate delete(path, opts), to: Memory
    defdelegate exists?(path, opts), to: Memory
    defdelegate url(path, opts), to: Memory
  end

  # Stores the file, and then neither says so nor reads it.
  defmodule LostStorage do
    @behaviour PhxMediaLibrary.Storage
    alias PhxMediaLibrary.Storage.Memory

    def put(path, content, opts) do
      Process.put(:lost, true)
      SilentStorage.put(path, content, opts)
    end

    def get(path, opts),
      do: if(Process.get(:lost), do: {:error, :timeout}, else: Memory.get(path, opts))

    defdelegate stat(path, header_bytes, opts), to: FullStorage
    defdelegate delete(path, opts), to: Memory
    defdelegate exists?(path, opts), to: Memory
    defdelegate url(path, opts), to: Memory
  end

  @moduletag :db

  setup do
    previous =
      for key <- [:strip_metadata, :disks, :repo, :image_processor],
          do: {key, Application.fetch_env(:phx_media_library, key)}

    photo = create_phone_photo()

    on_exit(fn ->
      File.rm(photo)

      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:phx_media_library, key, value)
          :error -> Application.delete_env(:phx_media_library, key)
        end
      end
    end)

    %{photo: photo, post: TestRepo.insert!(%PhxMediaLibrary.TestPost{title: "Trip"})}
  end

  describe "an upload" do
    test "is stored clean by default, and shown as before", %{post: post, photo: photo} do
      uploaded = File.read!(photo)
      media = add(post, photo, :images)
      stored = original(media)

      assert private(stored) == []
      assert {media.metadata["width"], media.metadata["height"]} == {600, 800}
      assert VipsImage.header_value(open(stored), "orientation") == {:ok, 6}

      # The record describes what is stored, and keeps the camera.
      assert media.size == byte_size(stored)
      assert Media.verify_integrity(media) == :ok
      assert media.metadata["exif"]["make"] == "Apple"

      # The caller's file is the caller's.
      assert File.read!(photo) == uploaded
    end

    test "loses what its collection says", %{post: post, photo: photo} do
      assert private(original(add(post, photo, :no_position))) == ~w(Make iptc-data xmp-data)

      assert private(original(add(post, photo, :no_editor))) ==
               ~w(GPSLatitude GPSLatitudeRef Make)

      assert private(original(add(post, photo, :camera_only))) == ~w(Make)
      assert original(add(post, photo, :as_uploaded)) == File.read!(photo)
    end

    test "loses what the config says, unless its collection says otherwise", context do
      %{post: post, photo: photo} = context
      Application.put_env(:phx_media_library, :strip_metadata, :gps)
      assert private(original(add(post, photo, :images))) == ~w(Make iptc-data xmp-data)
      assert private(original(add(post, photo, :camera_only))) == ~w(Make)

      Application.put_env(:phx_media_library, :strip_metadata, false)
      assert original(add(post, photo, :images)) == File.read!(photo)
    end

    test "is stored clean in every format with metadata", %{post: post} do
      heic = Path.expand("../fixtures/phone.heic", __DIR__)
      photos = for format <- [:png, :webp, :avif], do: create_phone_photo(format: format)
      on_exit(fn -> Enum.each(photos, &File.rm/1) end)

      for photo <- [heic | photos] do
        assert private(File.read!(photo)) != []
        # libvips may be built without a HEIC decoder, which logs.
        {media, _log} = with_log(fn -> add(post, photo, :any_image) end)
        stored = original(media)
        # In AVIF and HEIC, the XMP is overwritten with spaces.
        assert private(stored) -- ["xmp-data"] == []
        refute stored =~ "xmpmeta"
        assert Media.verify_integrity(media) == :ok
      end
    end

    test "is stored clean without an image library", %{post: post, photo: photo} do
      Application.put_env(
        :phx_media_library,
        :image_processor,
        PhxMediaLibrary.ImageProcessor.Null
      )

      Application.put_env(:phx_media_library, :strip_metadata, false)
      media = add(post, photo, :images)
      assert private(original(media)) != []

      Application.delete_env(:phx_media_library, :strip_metadata)
      assert private(original(add(post, photo, :images))) == []

      assert {:ok, %{done: 1, failed: 0}} = Doctor.repair(id: media.id, rebuild: [:originals])
      assert private(original(media)) == []
    end

    test "of an animated WebP keeps its frames", %{post: post} do
      animation = create_animated_image(:webp)
      on_exit(fn -> File.rm(animation) end)

      media = add(post, animation, :any_image)
      assert Image.pages(Image.from_binary!(original(media))) == 3
      assert media.metadata["animated"] == true
    end

    test "that can't be followed is stored as it came, and logged", %{post: post, photo: photo} do
      # Cut off before the picture.
      <<head::binary-size(20), _::binary>> = File.read!(photo)
      broken = Path.join(System.tmp_dir!(), "broken_#{Ecto.UUID.generate()}.jpg")
      File.write!(broken, head)
      on_exit(fn -> File.rm(broken) end)

      log =
        capture_log(fn ->
          assert original(add(post, broken, :any_image_dropped)) == head
        end)

      assert log =~ "stored with its metadata"
    end

    test "that doesn't start like its type is logged too", %{post: post, photo: photo} do
      File.write!(photo, "not a photo")

      for {type, logged?} <- [{"image/jpeg", true}, {"image/gif", false}] do
        {result, log} = with_log(fn -> Pipeline.stripped(post, :images, type, photo) end)
        assert result == :unchanged
        assert log =~ "stored with its metadata" == logged?
      end
    end

    test "of another type is stored as it came", %{post: post} do
      gif = create_temp_image(format: :gif)
      on_exit(fn -> File.rm(gif) end)
      assert original(add(post, gif, :images)) == File.read!(gif)
    end
  end

  test "an import is stored clean", %{post: post, photo: photo} do
    assert {:ok, %{inserted: 1}} =
             PhxMediaLibrary.import_media([%{model: post, collection: :images, source: photo}])

    media = PhxMediaLibrary.get_first_media(post, :images)
    assert private(original(media)) == []
    assert media.size == byte_size(original(media))
    assert Media.verify_integrity(media) == :ok
    assert media.metadata["exif"]["make"] == "Apple"
  end

  test "a direct upload is replaced by a clean one", %{post: post, photo: photo} do
    storage = Config.storage_adapter(:memory)

    for {collection, private} <- [images: [], camera_only: ~w(Make)] do
      key = "posts/#{post.id}/#{Ecto.UUID.generate()}/photo.jpg"
      :ok = StorageWrapper.put(storage, key, File.read!(photo))

      assert {:ok, media} =
               PhxMediaLibrary.complete_external_upload(post, collection, key,
                 filename: "photo.jpg",
                 disk: :memory,
                 # Of the file as the browser sent it.
                 checksum: Media.compute_checksum(File.read!(photo), "md5"),
                 checksum_algorithm: "md5"
               )

      {:ok, stored} = StorageWrapper.get(storage, key)
      assert private(stored) == private
      assert media.size == byte_size(stored)
      assert Media.verify_integrity(media) == :ok
      assert media.metadata["exif"]["make"] == "Apple"
    end
  end

  test "a direct upload that fails can be repeated", %{post: post, photo: photo} do
    add_disk(:full, FullStorage)
    storage = Config.storage_adapter(:memory)
    key = "posts/#{post.id}/#{Ecto.UUID.generate()}/photo.jpg"
    :ok = StorageWrapper.put(storage, key, File.read!(photo))

    complete = fn disk ->
      PhxMediaLibrary.complete_external_upload(post, :images, key,
        filename: "photo.jpg",
        disk: disk,
        checksum: Media.compute_checksum(File.read!(photo))
      )
    end

    # The storage can't be written to: no record of a clean file.
    assert complete.(:full) == {:error, :enospc}
    assert PhxMediaLibrary.get_media(post, :images) == []

    # The record is refused: the file is as it was sent.
    Application.put_env(:phx_media_library, :repo, PhxMediaLibrary.RefusingRepo)
    assert complete.(:memory) == {:error, :refused}
    # A storage may take longer than the default 15 seconds.
    assert_received {:transaction, timeout: :infinity}
    assert StorageWrapper.get(storage, key) == {:ok, File.read!(photo)}

    Application.put_env(:phx_media_library, :repo, TestRepo)
    assert {:ok, media} = complete.(:memory)
    assert Media.verify_integrity(media) == :ok
    assert media.metadata["exif"]["make"] == "Apple"
  end

  test "a file that was stored without an answer counts as stored", context do
    %{post: post, photo: photo} = context
    add_disk(:silent, SilentStorage)
    storage = Config.storage_adapter(:memory)
    key = "posts/#{post.id}/#{Ecto.UUID.generate()}/photo.jpg"
    :ok = StorageWrapper.put(storage, key, File.read!(photo))

    assert {:ok, media} =
             PhxMediaLibrary.complete_external_upload(post, :images, key,
               filename: "photo.jpg",
               disk: :silent
             )

    assert Media.verify_integrity(media) == :ok
    assert private(original(media)) == []

    # And stored media, sent again as it was.
    :ok = StorageWrapper.put(storage, key, File.read!(photo))
    {:ok, media} = Media.save_changes(media, Pipeline.describe(File.read!(photo)))
    assert {:ok, media} = Pipeline.strip_original(media)
    assert Media.verify_integrity(media) == :ok
  end

  test "a storage that fails to say what it has is logged", %{post: post, photo: photo} do
    media = add_as_before(post, photo, :images)
    add_disk(:lost, LostStorage)
    path = PathGenerator.relative_path(media, nil)
    :ok = StorageWrapper.put(Config.storage_adapter(:memory), path, original(media))
    {:ok, media} = Media.save_changes(media, disk: "lost")

    log = capture_log(fn -> assert Pipeline.strip_original(media) == {:error, :timeout} end)
    assert log =~ "can't tell whether #{path} was replaced"
    assert TestRepo.reload!(media).checksum == media.checksum
  end

  test "a checksum that isn't the photo's is replaced, and logged", %{post: post, photo: photo} do
    clean = add(post, photo, :images)
    storage = Config.storage_adapter(:memory)
    key = "posts/#{post.id}/#{Ecto.UUID.generate()}/photo.jpg"
    :ok = StorageWrapper.put(storage, key, original(clean))

    {{:ok, media}, log} =
      with_log(fn ->
        PhxMediaLibrary.complete_external_upload(post, :images, key,
          filename: "photo.jpg",
          disk: :memory,
          checksum: Media.compute_checksum(File.read!(photo))
        )
      end)

    assert Media.verify_integrity(media) == :ok
    assert log =~ "isn't that of the stored file"
  end

  test "a clean direct upload keeps the caller's checksum", %{post: post} do
    storage = Config.storage_adapter(:memory)
    png = create_temp_image(format: :gif)
    on_exit(fn -> File.rm(png) end)
    key = "posts/#{post.id}/#{Ecto.UUID.generate()}/plain.gif"
    :ok = StorageWrapper.put(storage, key, File.read!(png))
    checksum = Media.compute_checksum(File.read!(png), "md5")

    {:ok, media} =
      PhxMediaLibrary.complete_external_upload(post, :images, key,
        filename: "plain.gif",
        disk: :memory,
        checksum: checksum,
        checksum_algorithm: "md5"
      )

    assert {media.checksum, media.checksum_algorithm} == {checksum, "md5"}
  end

  test "a copy and a move keep the camera in the record", %{post: post, photo: photo} do
    media = add(post, photo, :images)

    {:ok, copy} = PhxMediaLibrary.copy_media(media, post, :webp_only)
    assert copy.metadata["exif"]["make"] == "Apple"

    # From here the source is the WebP, which was turned when it was made.
    {:ok, moved} = PhxMediaLibrary.move_media(TestRepo.reload!(copy), post, :images)
    assert moved.metadata["exif"]["make"] == "Apple"
    refute Map.has_key?(moved.metadata["exif"], "orientation")
    assert {moved.metadata["width"], moved.metadata["height"]} == {600, 800}
  end

  test "a copy has no metadata when none is extracted", %{post: post, photo: photo} do
    media = add(post, photo, :images)
    previous = Application.fetch_env(:phx_media_library, :extract_metadata)
    Application.put_env(:phx_media_library, :extract_metadata, false)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:phx_media_library, :extract_metadata, value)
        :error -> Application.delete_env(:phx_media_library, :extract_metadata)
      end
    end)

    {:ok, copy} = PhxMediaLibrary.copy_media(media, post, :images)
    refute Map.has_key?(copy.metadata, "exif")
  end

  describe "stored media" do
    test "loses the position in its record too", context do
      for {collection, value} <- [images: true, as_uploaded: false] do
        media = add(context.post, context.photo, collection)
        exif = Map.put(media.metadata["exif"], "gps", %{"latitude" => 42.69})
        metadata = Map.put(media.metadata, "exif", exif)
        {:ok, media} = Media.save_changes(media, metadata: metadata)

        {:ok, _} = Doctor.repair(id: media.id, rebuild: [:originals])
        exif = TestRepo.reload!(media).metadata["exif"]
        assert Map.has_key?(exif, "gps") != value
        assert exif["make"] == "Apple"
      end
    end

    test "is as before when the storage can't be written to", context do
      media = add_as_before(context.post, context.photo, :images)
      path = PathGenerator.relative_path(media, nil)
      :ok = StorageWrapper.put(Config.storage_adapter(:memory), path, original(media))

      add_disk(:full, FullStorage)
      {:ok, media} = Media.save_changes(media, disk: "full")

      assert Pipeline.strip_original(media) == {:error, :enospc}
      assert TestRepo.reload!(media).checksum == media.checksum
    end

    test "is cleaned by --rebuild --only originals, and by nothing else", context do
      media = add_as_before(context.post, context.photo, :images)
      targets = [:metadata, :webp, :avif, :conversions, :responsive, :placeholders]
      assert {:ok, %{failed: 0}} = Doctor.repair(id: media.id, rebuild: targets)
      assert original(media) == File.read!(context.photo)

      assert {:ok, %{failed: 0}} = Doctor.repair(id: media.id, rebuild: [:originals])

      media = TestRepo.reload!(media)
      assert private(original(media)) == []
      assert media.size == byte_size(original(media))
      assert Media.verify_integrity(media) == :ok
      assert media.metadata["exif"]["make"] == "Apple"

      # Reading the clean file again doesn't take the camera away.
      assert {:ok, %{failed: 0}} = Doctor.repair(id: media.id, rebuild: [:metadata])
      assert TestRepo.reload!(media).metadata["exif"]["make"] == "Apple"
      assert {:skip, :clean} = Pipeline.strip_original(media)
    end

    test "that has only its WebP left gets that one cleaned", %{post: post} do
      dirty = create_phone_photo(format: :webp)
      on_exit(fn -> File.rm(dirty) end)
      photo = create_phone_photo()
      on_exit(fn -> File.rm(photo) end)

      media = add(post, photo, :webp_only)
      storage = Config.storage_adapter(media.disk)
      webp = media.custom_properties["webp"]
      :ok = StorageWrapper.put(storage, webp, File.read!(dirty))

      assert {:ok, %{failed: 0}} = Doctor.repair(id: media.id, rebuild: [:originals])

      {:ok, stored} = StorageWrapper.get(storage, webp)
      assert private(stored) == []
      # They are the original's.
      assert Map.take(TestRepo.reload!(media), [:size, :checksum]) ==
               Map.take(media, [:size, :checksum])
    end

    test "isn't touched when the setting is off, or the file isn't the record's", context do
      media = add(context.post, context.photo, :as_uploaded)
      assert {:skip, :disabled} = Pipeline.strip_original(media)

      media = add_as_before(context.post, context.photo, :images)
      {:ok, media} = Media.save_changes(media, checksum: String.duplicate("0", 64))
      assert {:error, :checksum_mismatch} = Pipeline.strip_original(media)
      assert original(media) == File.read!(context.photo)

      # Also when there is nothing to remove.
      media = add(context.post, context.photo, :images)
      {:ok, media} = Media.save_changes(media, checksum: String.duplicate("0", 64))
      assert {:error, :checksum_mismatch} = Pipeline.strip_original(media)
    end

    test "isn't touched when the record can't be saved", context do
      media = add_as_before(context.post, context.photo, :images)
      TestRepo.delete!(media)

      assert_raise Ecto.StaleEntryError, fn -> Pipeline.strip_original(media) end
      assert original(media) == File.read!(context.photo)
    end
  end

  describe "the setting" do
    test "is checked when the collection is declared" do
      for value <- [true, :metadata, "gps", [:gps, :camera], [:all], 1] do
        assert_raise ArgumentError, ~r/collection :photos: strip_metadata: must be/, fn ->
          Collection.new(:photos, strip_metadata: value)
        end
      end

      for value <- [false, :all, :gps, :exif, :editor_meta, [:gps, :editor_meta], [], nil],
          do: assert(Collection.new(:photos, strip_metadata: value).strip_metadata == value)
    end

    test "falls back from the collection to the config to everything" do
      Application.delete_env(:phx_media_library, :strip_metadata)

      assert Model.strip_metadata(PhxMediaLibrary.TestPost, :images) == [
               :gps,
               :exif,
               :editor_meta
             ]

      Application.put_env(:phx_media_library, :strip_metadata, [:gps, :editor_meta])
      assert Model.strip_metadata(PhxMediaLibrary.TestPost, :images) == [:gps, :editor_meta]
      assert Model.strip_metadata(PhxMediaLibrary.TestPost, :as_uploaded) == []
      Application.put_env(:phx_media_library, :strip_metadata, :everything)
      assert_raise ArgumentError, ~r/got :everything/, fn -> Config.strip_metadata() end
    end
  end

  defp add(post, path, collection) do
    {:ok, media} = post |> PhxMediaLibrary.add(path) |> PhxMediaLibrary.to_collection(collection)
    TestRepo.reload!(media)
  end

  defp add_disk(name, adapter) do
    disks = Application.get_env(:phx_media_library, :disks)
    disk = {name, adapter: adapter, base_url: "/#{name}"}
    Application.put_env(:phx_media_library, :disks, disks ++ [disk])
  end

  # As 0.10 stored it.
  defp add_as_before(post, path, collection) do
    Application.put_env(:phx_media_library, :strip_metadata, false)
    media = add(post, path, collection)
    Application.delete_env(:phx_media_library, :strip_metadata)
    media
  end

  defp original(media) do
    storage = Config.storage_adapter(media.disk)
    {:ok, content} = StorageWrapper.get(storage, PathGenerator.relative_path(media, nil))
    content
  end

  defp open(content) do
    {:ok, image} = VipsImage.new_from_buffer(content)
    image
  end

  defp private(content) do
    {:ok, fields} = VipsImage.header_field_names(open(content))

    fields
    |> Enum.filter(&(&1 =~ ~r/GPS|Make|xmp-data|iptc-data/))
    |> Enum.map(&String.replace(&1, ~r/^exif-ifd\d-/, ""))
    |> Enum.sort()
  end
end
