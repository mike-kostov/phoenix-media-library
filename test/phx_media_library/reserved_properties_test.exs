defmodule PhxMediaLibrary.ReservedPropertiesTest do
  # Deleting media deletes the files its custom_properties name under "webp"
  # and "avif", so only the library may set those keys.
  use PhxMediaLibrary.DataCase, async: false

  import PhxMediaLibrary.Fixtures

  alias PhxMediaLibrary.{Config, Media, PathGenerator, StorageWrapper}

  @moduletag :db

  setup do
    txt = create_temp_file("notes", "notes.txt")
    on_exit(fn -> File.rm(txt) end)
    %{txt: txt, storage: Config.storage_adapter(:memory)}
  end

  defp add(txt, properties \\ %{}) do
    create_test_post()
    |> PhxMediaLibrary.add(txt)
    |> PhxMediaLibrary.with_custom_properties(properties)
    |> PhxMediaLibrary.to_collection(:images, disk: :memory)
  end

  test "a property can't point one media item at another's file", %{txt: txt, storage: storage} do
    {:ok, other} = add(txt)
    {:ok, media} = add(txt)
    path = PathGenerator.relative_path(other, nil)

    for key <- ["avif", :avif, "webp", "webp_width", "webp_height"] do
      assert {:error, {:reserved_properties, [name]}} =
               Media.update_custom_properties(media, %{key => path})

      assert name == to_string(key)
    end

    assert :ok = Media.delete(TestRepo.reload!(media))
    assert StorageWrapper.exists?(storage, path)
  end

  test "uploads refuse them, as strings or atoms", %{txt: txt} do
    assert {:error, {:reserved_properties, ["avif"]}} = add(txt, %{"avif" => "a.avif"})
    assert {:error, {:reserved_properties, ["webp"]}} = add(txt, %{webp: "a.webp"})
    assert TestRepo.all(Media) == []
  end

  test "imports refuse them", %{txt: txt} do
    entry = %{
      model: create_test_post(),
      collection: :images,
      source: txt,
      custom_properties: %{"webp" => "a.webp"}
    }

    assert {:ok, %{inserted: 0, failed: [{^entry, {:reserved_properties, ["webp"]}}]}} =
             PhxMediaLibrary.import_media([entry], disk: :memory)
  end

  test "direct uploads refuse them, and keep the object for another try", %{storage: storage} do
    post = create_test_post()
    path = "posts/#{post.id}/#{Ecto.UUID.generate()}/notes.txt"
    :ok = StorageWrapper.put(storage, path, "notes")

    complete = fn properties ->
      PhxMediaLibrary.complete_external_upload(post, :images, path,
        filename: "notes.txt",
        disk: :memory,
        custom_properties: properties
      )
    end

    assert {:error, {:reserved_properties, ["avif"]}} = complete.(%{"avif" => "a.avif"})
    assert {:ok, _media} = complete.(nil)
  end

  # copy_media/4 carries it over from media added by URL.
  test "an upload may set source_url", %{txt: txt} do
    assert {:ok, media} = add(txt, %{"source_url" => "https://example.com/notes.txt"})
    assert media.custom_properties["source_url"] == "https://example.com/notes.txt"
  end
end
