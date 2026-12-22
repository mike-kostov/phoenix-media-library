defmodule PhxMediaLibrary.PrivatePhotosTest do
  # Spec 05: what a phone adds to a photo, first of all where it was taken,
  # goes neither into the files made from it nor into the record.
  use PhxMediaLibrary.DataCase, async: false

  import PhxMediaLibrary.Fixtures

  alias PhxMediaLibrary.{Config, Doctor, Media, PathGenerator, StorageWrapper}
  alias Vix.Vips.Image, as: VipsImage
  alias Vix.Vips.Operation

  @moduletag :db

  setup do
    photo = create_phone_photo()
    on_exit(fn -> File.rm(photo) end)
    %{photo: photo, post: TestRepo.insert!(%PhxMediaLibrary.TestPost{title: "Trip"})}
  end

  test "the fixture has what these tests look for", %{photo: photo} do
    assert private_fields(File.read!(photo)) ==
             ~w(GPSLatitude GPSLatitudeRef Make iptc-data xmp-data)
  end

  for collection <- [:images, :responsive_plain, :responsive_webp, :avif_responsive, :webp_capped],
      format <- [:jpg, :png, :webp] do
    test "no file made from a #{format} in #{collection} has it", %{post: post} do
      photo = create_phone_photo(format: unquote(format))
      on_exit(fn -> File.rm(photo) end)

      made = post |> add(photo, unquote(collection)) |> made_files()

      assert made != []
      for {path, content} <- made, do: assert({path, private_fields(content)} == {path, []})
    end
  end

  test "strip_metadata: false stores the original as it was uploaded", context do
    %{post: post, photo: photo} = context
    media = add(post, photo, :as_uploaded)
    storage = Config.storage_adapter(media.disk)

    assert StorageWrapper.get(storage, PathGenerator.relative_path(media, nil)) ==
             File.read(photo)
  end

  test "the record has the rest of the EXIF, not the position", %{post: post, photo: photo} do
    media = add(post, photo, :images)

    assert media.metadata["exif"]["make"] == "Apple"
    refute Map.has_key?(media.metadata["exif"], "gps")
    refute inspect(media.metadata) =~ ~r/gps/i
  end

  test "a wide-gamut photo keeps its profile, so its colors stay", %{post: post} do
    path = Path.join(System.tmp_dir!(), "p3_#{System.unique_integer([:positive])}.jpg")
    on_exit(fn -> File.rm(path) end)
    {:ok, p3} = Operation.icc_transform(Image.new!(400, 300, color: :red), "p3")
    :ok = Operation.jpegsave(p3, path)

    for {file, content} <- post |> add(path, :responsive_webp) |> made_files() do
      {:ok, image} = VipsImage.new_from_buffer(content)
      {:ok, fields} = VipsImage.header_field_names(image)
      assert {file, "icc-profile-data" in fields} == {file, true}
    end
  end

  # In :no_avif, the copies are left from when the collection asked for them.
  for collection <- [:avif_responsive, :no_avif] do
    test "a rebuild in #{collection} clears media stored before", context do
      media = add(context.post, context.photo, :avif_responsive)
      storage = Config.storage_adapter(media.disk)
      dirty = File.read!(context.photo)
      made = made_files(media)
      assert length(made) > 6
      for {path, _content} <- made, do: :ok = StorageWrapper.put(storage, path, dirty)

      {:ok, media} =
        Media.save_changes(media,
          collection_name: to_string(unquote(collection)),
          metadata: put_in(media.metadata, ["exif", "gps"], "%Image.Exif.Gps{...}")
        )

      assert {:ok, %{failed: 0}} =
               Doctor.repair(
                 id: media.id,
                 rebuild: [:metadata, :webp, :avif, :conversions, :responsive, :placeholders]
               )

      media = TestRepo.reload!(media)
      refute Map.has_key?(media.metadata["exif"], "gps")
      assert media.metadata["exif"]["make"] == "Apple"
      assert is_binary(media.custom_properties["avif"])

      for {path, content} <- made_files(media),
          do: assert({path, private_fields(content)} == {path, []})
    end
  end

  test "the position leaves the record also when the file has no EXIF now", %{post: post} do
    # A GIF has no EXIF.
    plain = create_temp_image(format: :gif)
    on_exit(fn -> File.rm(plain) end)
    media = add(post, plain, :images)

    {:ok, media} =
      Media.save_changes(media,
        metadata: Map.put(media.metadata, "exif", %{"gps" => "x", "make" => "Apple"})
      )

    assert {:ok, %{failed: 0}} = Doctor.repair(id: media.id, rebuild: [:metadata])
    assert TestRepo.reload!(media).metadata["exif"] == %{"make" => "Apple"}
  end

  defp add(post, path, collection) do
    {:ok, media} = post |> PhxMediaLibrary.add(path) |> PhxMediaLibrary.to_collection(collection)
    TestRepo.reload!(media)
  end

  # Every stored file but the original, with its content.
  defp made_files(media) do
    storage = Config.storage_adapter(media.disk)

    for path <- Media.owned_paths(media) -- [PathGenerator.relative_path(media, nil)] do
      {:ok, content} = StorageWrapper.get(storage, path)
      {path, content}
    end
  end

  defp private_fields(content) do
    {:ok, image} = VipsImage.new_from_buffer(content)
    {:ok, fields} = VipsImage.header_field_names(image)

    fields
    |> Enum.filter(&(&1 =~ ~r/GPS|Make|xmp-data|iptc-data/))
    |> Enum.map(&String.replace(&1, ~r/^exif-ifd\d-/, ""))
    |> Enum.sort()
  end
end
