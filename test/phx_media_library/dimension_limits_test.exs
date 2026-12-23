defmodule PhxMediaLibrary.DimensionLimitsTest do
  # Spec 02, F5: per-collection minimum and maximum image dimensions.
  use PhxMediaLibrary.DataCase, async: false

  import PhxMediaLibrary.Fixtures

  alias PhxMediaLibrary.{Blurhash, Collection, Media, ValidationError}

  @moduletag :db

  defp add(width, height) do
    image = create_temp_image(format: :png, width: width, height: height)
    on_exit(fn -> File.rm(image) end)

    result =
      create_test_post() |> PhxMediaLibrary.add(image) |> PhxMediaLibrary.to_collection(:sized)

    with {:ok, media} <- result, do: on_exit(fn -> Media.delete_files(media) end)
    result
  end

  test "images inside the limits are stored" do
    assert {:ok, _media} = add(200, 200)
    assert {:ok, _media} = add(100, 80)
    assert {:ok, _media} = add(500, 400)
  end

  test "each limit is its own error, naming the value and the limit" do
    assert {:error, {:image_too_narrow, 99, 100}} = add(99, 200)
    assert {:error, {:image_too_short, 79, 80}} = add(200, 79)
    assert {:error, {:image_too_wide, 501, 500}} = add(501, 200)
    assert {:error, {:image_too_tall, 401, 400}} = add(200, 401)
  end

  test "files that aren't images aren't measured" do
    txt = create_temp_file("notes", "notes.txt")
    on_exit(fn -> File.rm(txt) end)

    assert {:ok, media} =
             create_test_post()
             |> PhxMediaLibrary.add(txt)
             |> PhxMediaLibrary.to_collection(:sized)

    Media.delete_files(media)
  end

  test "collections without limits accept any size" do
    image = create_temp_image(format: :png, width: 10, height: 10)
    on_exit(fn -> File.rm(image) end)

    assert {:ok, media} =
             create_test_post()
             |> PhxMediaLibrary.add(image)
             |> PhxMediaLibrary.to_collection(:images)

    Media.delete_files(media)
  end

  test "an invalid limit is a configuration error" do
    assert_raise ArgumentError, ~r/min_width must be a positive integer/, fn ->
      Collection.new(:avatar, min_width: "200")
    end
  end

  test "ValidationError has a readable message" do
    error = ValidationError.exception(reason: :image_too_narrow, value: 99, constraint: 100)
    assert error.message == "Image is too narrow (99px, minimum width is 100px)"
  end

  # Image.open/1 takes what follows a "[" in a path for options, so the photo
  # couldn't be opened, and passed the limits unchecked.
  describe "a path with square brackets" do
    for name <- [
          "photo[1].png",
          "photo [a=b] [2].png",
          "photo[1]",
          "photo.png[shrink=2]",
          "folder[1]/photo.png"
        ] do
      test "#{name} is checked and processed" do
        dir = Path.join(System.tmp_dir!(), "brackets_#{System.unique_integer([:positive])}")
        File.mkdir_p!(Path.dirname(Path.join(dir, unquote(name))))
        on_exit(fn -> File.rm_rf!(dir) end)

        add = fn size, collection ->
          path = Path.join(dir, unquote(name))
          File.cp!(create_temp_image(size), path)

          create_test_post()
          |> PhxMediaLibrary.add(path)
          |> PhxMediaLibrary.to_collection(collection)
        end

        assert {:error, {:image_too_narrow, 40, 100}} = add.([width: 40, height: 90], :sized)
        assert {:ok, media} = add.([width: 200, height: 150], :sized)
        assert %{"width" => 200, "height" => 150} = media.metadata
        assert TestRepo.reload(media).generated_conversions["thumb"]
        Media.delete_files(media)

        assert {:ok, _hash} = Blurhash.generate(Path.join(dir, unquote(name)))
      end
    end
  end
end
