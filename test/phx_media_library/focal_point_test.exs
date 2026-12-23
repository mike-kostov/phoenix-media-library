defmodule PhxMediaLibrary.FocalPointTest do
  use PhxMediaLibrary.DataCase, async: false

  import PhxMediaLibrary.Fixtures

  alias PhxMediaLibrary.{
    Conversion,
    Conversions,
    ImageProcessor,
    Media,
    PathGenerator,
    RecordingAsyncProcessor
  }

  @moduletag :db

  # A grey 900x300 image with a red square at the far left, centred at
  # {0.1, 0.5}, which a centre crop leaves out.
  defp image(width \\ 900, height \\ 300) do
    side = div(height, 3)
    {:ok, background} = Image.new(width, height, color: [200, 200, 200])
    {:ok, subject} = Image.new(side, side, color: [220, 30, 30])

    {:ok, image} =
      Image.compose(background, subject, x: div(width, 30), y: div(height - side, 2))

    image
  end

  defp convert(image, opts) do
    conversion = Conversion.new(:t, [width: 150, height: 150, fit: :cover] ++ opts)
    {:ok, image} = ImageProcessor.Image.apply_conversion(image, conversion)
    image
  end

  # How red the image is: above 0 with some of the subject in it.
  defp red(image) do
    {:ok, [r, g | _]} = Image.average(image)
    round(r - g)
  end

  defp size(image), do: {Image.width(image), Image.height(image)}

  describe "crop:" do
    test "the centre is the default, unchanged" do
      image = image()
      {:ok, before} = Image.thumbnail(image, 150, height: 150, fit: :cover)

      for opts <- [[], [crop: :center]] do
        assert Image.write!(convert(image, opts), :memory, suffix: ".png") ==
                 Image.write!(before, :memory, suffix: ".png")
      end

      assert red(convert(image, [])) == 0
    end

    test ":attention and :entropy find the subject" do
      for crop <- [:attention, :entropy] do
        cropped = convert(image(), crop: crop)
        assert red(cropped) > 20
        assert size(cropped) == {150, 150}
      end
    end

    test "a point is kept, as near the middle as the edges allow" do
      assert red(convert(image(), crop: {0.1, 0.5})) > 20
      assert red(convert(image(), crop: {0.9, 0.5})) == 0

      # At 450x150 the square spans x 15..65. Around 0.5 of 450 the crop
      # starts at 150; around 0.25 at 38, so part of the square is in.
      full = red(convert(image(), crop: {0.0, 0.0}))
      part = red(convert(image(), crop: {0.25, 0.5}))
      assert part > 0 and part < full
    end

    test "works along the other axis" do
      {:ok, turned} = Image.rotate(image(), 90)
      assert red(convert(turned, crop: {0.5, 0.1})) > 20
      assert red(convert(turned, crop: {0.5, 0.9})) == 0
    end

    test "gives the exact size for any shape, larger or smaller than the box" do
      for {w, h} <- [{900, 300}, {301, 907}, {40, 31}, {150, 150}, {3000, 7}],
          point <- [{0.0, 0.0}, {0.33, 0.77}, {1.0, 1.0}],
          fit <- [:cover, :crop] do
        {:ok, image} = Image.new(w, h, color: [1, 2, 3])

        conversion = Conversion.new(:t, width: 97, height: 61, fit: fit, crop: point)
        assert {:ok, cropped} = ImageProcessor.Image.apply_conversion(image, conversion)
        assert size(cropped) == {97, 61}
      end
    end

    test "what isn't valid, or can't do anything, raises" do
      box = [width: 150, height: 150, fit: :cover]

      for crop <- [:left, {0.5}, {1.2, 0.5}, {-0.1, 0}, {"0.5", 0.5}, "center"] do
        assert_raise ArgumentError, ~r/conversion :t: crop: /, fn ->
          Conversion.new(:t, [crop: crop] ++ box)
        end
      end

      for opts <- [[width: 150, height: 150], [width: 150, fit: :cover]] do
        assert_raise ArgumentError, ~r/needs width:, height: and fit: :cover/, fn ->
          Conversion.new(:t, [crop: :attention] ++ opts)
        end
      end

      assert %Conversion{crop: {0, 1}} = Conversion.new(:t, [crop: {0, 1}] ++ box)
    end
  end

  describe "set_focal_point/2" do
    setup do
      path = Path.join(System.tmp_dir!(), "focal_#{System.unique_integer([:positive])}.png")
      Image.write!(image(), path)
      on_exit(fn -> File.rm(path) end)

      {:ok, media} =
        create_test_post()
        |> PhxMediaLibrary.add(path)
        |> PhxMediaLibrary.to_collection(:images, disk: :local)

      on_exit(fn -> Media.delete_files(media) end)
      %{media: TestRepo.reload!(media)}
    end

    defp stored(media, conversion),
      do: media |> bytes(conversion) |> Image.from_binary!()

    defp bytes(media, conversion),
      do: media |> PathGenerator.full_path(conversion) |> File.read!()

    test "makes the cropped conversions again, and only those", %{media: media} do
      assert red(stored(media, :thumb)) == 0
      thumb = bytes(media, :thumb)
      preview = PathGenerator.full_path(media, :preview)
      File.write!(preview, "untouched")

      assert {:ok, pointed} = PhxMediaLibrary.set_focal_point(media, {0.1, 0.5})
      assert Media.focal_point(pointed) == {0.1, 0.5}
      pointed = TestRepo.reload!(pointed)
      assert Media.focal_point(pointed) == {0.1, 0.5}
      assert Media.processing_status(pointed) == :done

      assert red(stored(pointed, :thumb)) > 20
      assert size(stored(pointed, :thumb)) == {150, 150}
      assert red(stored(pointed, :banner)) > 0
      assert File.read!(preview) == "untouched"

      assert {:ok, cleared} = PhxMediaLibrary.set_focal_point(pointed, nil)
      assert Media.focal_point(cleared) == nil
      refute Map.has_key?(cleared.custom_properties, "focal_point")
      assert bytes(cleared, :thumb) == thumb
    end

    test "a rebuild and a copy keep it", %{media: media} do
      {:ok, media} = PhxMediaLibrary.set_focal_point(media, {0.1, 0.5})
      File.rm!(PathGenerator.full_path(media, :thumb))
      :ok = PhxMediaLibrary.Pipeline.conversions(media)
      assert red(stored(media, :thumb)) > 20

      {:ok, copy} = PhxMediaLibrary.copy_media(media, create_test_post(), :images, disk: :local)
      copy = TestRepo.reload!(copy)
      on_exit(fn -> Media.delete_files(copy) end)
      assert Media.focal_point(copy) == {0.1, 0.5}
      assert red(stored(copy, :thumb)) > 20
    end

    test "a point outside the image is refused", %{media: media} do
      for point <- [{1.5, 0}, {-0.1, 0.5}, {0.5, nil}, "0.5", {1, 2, 3}] do
        assert {:error, {:invalid_focal_point, ^point}} =
                 PhxMediaLibrary.set_focal_point(media, point)
      end

      assert Media.focal_point(TestRepo.reload!(media)) == nil
    end

    test "only the library sets the property", %{media: media} do
      for key <- ["focal_point", :focal_point] do
        assert {:error, {:reserved_properties, ["focal_point"]}} =
                 Media.update_custom_properties(media, %{key => %{"x" => 0.1, "y" => 0.1}})
      end
    end

    test "keeps what another process stored since the media was read", %{media: media} do
      {:ok, _} = Media.update_alt_text(media, "A red square")
      {:ok, pointed} = PhxMediaLibrary.set_focal_point(media, {0.1, 0.5})
      assert pointed.custom_properties["alt"] == "A red square"

      assert {:error, :not_found} =
               PhxMediaLibrary.set_focal_point(%{media | id: Ecto.UUID.generate()}, nil)
    end

    test "an app's own value under that name is no point" do
      for value <- ["left", %{"x" => 3, "y" => 0}, %{"x" => 0.5}, [0.1, 0.2], nil] do
        assert Media.focal_point(%Media{custom_properties: %{"focal_point" => value}}) == nil
      end

      assert Media.focal_point(%Media{custom_properties: nil}) == nil
    end

    test "queues one job with the cropped conversions", %{media: media} do
      processor = Application.fetch_env!(:phx_media_library, :async_processor)
      Application.put_env(:phx_media_library, :async_processor, RecordingAsyncProcessor)
      RecordingAsyncProcessor.record_to(self())
      on_exit(fn -> Application.put_env(:phx_media_library, :async_processor, processor) end)

      id = media.id
      {:ok, media} = PhxMediaLibrary.set_focal_point(media, {0.1, 0.5})
      assert_received {:process_async, ^id, [:thumb, :banner]}
      assert Media.processing_status(media) == :queued
      assert Media.processing_status(TestRepo.reload!(media)) == :queued

      # The same point again: nothing to do once it is done. Until then the
      # job may be lost, or was never queued, or be the upload's, which makes
      # all of them.
      {:ok, _} = PhxMediaLibrary.set_focal_point(media, {0.1, 0.5})
      assert_received {:process_async, ^id, [:thumb, :preview, :banner]}
      :ok = Conversions.process(media, [])
      {:ok, _} = PhxMediaLibrary.set_focal_point(media, {0.1, 0.5})
      refute_received {:process_async, _, _}
    end

    test "after a failure all conversions are made again", %{media: media} do
      File.rm!(PathGenerator.full_path(media, :preview))
      now = DateTime.truncate(DateTime.utc_now(), :second)

      {:ok, media} =
        Media.save_changes(media,
          generated_conversions: Map.delete(media.generated_conversions, "preview"),
          processing_finished_at: nil,
          processing_failed_at: now
        )

      {:ok, media} = PhxMediaLibrary.set_focal_point(media, {0.1, 0.5})
      media = TestRepo.reload!(media)
      assert Media.processing_status(media) == :done
      assert File.exists?(PathGenerator.full_path(media, :preview))
    end

    test "nil also removes a value that is no point", %{media: media} do
      {:ok, media} =
        Media.save_changes(media,
          custom_properties: Map.put(media.custom_properties, "focal_point", "left")
        )

      {:ok, media} = PhxMediaLibrary.set_focal_point(media, nil)
      refute Map.has_key?(media.custom_properties, "focal_point")
    end

    test "the last point wins when it is set while a job runs", %{media: media} do
      conversions =
        media |> PhxMediaLibrary.Model.conversions(:images) |> Enum.filter(&(&1.name == :thumb))

      {:ok, media} = PhxMediaLibrary.set_focal_point(media, {0.9, 0.5})
      test = self()

      # Another process sets the point after this job has read the media.
      handler = "focal-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:phx_media_library, :conversion, :stop],
        fn _, _, _, _ ->
          if Process.get(:set) == nil and self() == test do
            Process.put(:set, true)
            row = TestRepo.reload!(media)

            Media.save_changes(row,
              custom_properties: %{"focal_point" => %{"x" => 0.1, "y" => 0.5}}
            )
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert :ok = Conversions.process(media, conversions)
      assert red(stored(media, :thumb)) > 20

      # Also when that job fails for another reason.
      {:ok, media} =
        media
        |> TestRepo.reload!()
        |> Media.save_changes(custom_properties: %{"focal_point" => %{"x" => 0.9, "y" => 0.5}})

      Process.delete(:set)
      broken = Conversion.new(:broken, width: 10, height: 10, format: :avif, quality: 1000)
      assert {:error, _} = Conversions.process(media, conversions ++ [broken])
      assert red(stored(media, :thumb)) > 20
    end

    test "cache_bust gives cropped conversions a new URL", %{media: media} do
      url = &PhxMediaLibrary.url(&1, &2, cache_bust: true)

      point = fn point ->
        {:ok, media} = PhxMediaLibrary.set_focal_point(media, point)
        TestRepo.reload!(media)
      end

      pointed = point.({0.1, 0.5})
      assert url.(pointed, nil) == url.(media, nil)
      assert url.(pointed, :preview) == url.(media, :preview)
      assert url.(pointed, :thumb) != url.(media, :thumb)
      assert url.(pointed, :thumb) =~ ~r/\?vsn=[0-9a-f]{8}$/
      assert url.(point.({0.2, 0.5}), :thumb) != url.(pointed, :thumb)
      assert url.(point.(nil), :thumb) == url.(media, :thumb)
    end

    # Or browsers and CDNs would keep the old file for the new URL.
    test "the URL is new only when the file is", %{media: media} do
      processor = Application.fetch_env!(:phx_media_library, :async_processor)
      Application.put_env(:phx_media_library, :async_processor, RecordingAsyncProcessor)
      RecordingAsyncProcessor.record_to(self())
      on_exit(fn -> Application.put_env(:phx_media_library, :async_processor, processor) end)
      url = &PhxMediaLibrary.url(&1, :thumb, cache_bust: true)

      {:ok, queued} = PhxMediaLibrary.set_focal_point(media, {0.1, 0.5})
      assert url.(queued) == url.(media)

      conversions =
        media |> PhxMediaLibrary.Model.conversions(:images) |> Enum.filter(&(&1.name == :thumb))

      :ok = Conversions.process(queued, conversions)
      assert url.(TestRepo.reload!(media)) != url.(media)
    end
  end

  test "a phone photo's point is in the photo as shown" do
    path = create_phone_photo()
    on_exit(fn -> File.rm(path) end)
    {:ok, image} = ImageProcessor.Image.open(path)

    # Red, with a blue square in the top right corner as shown.
    corner = convert(image, crop: {1.0, 0.0}, height: 100)
    other = convert(image, crop: {0.0, 1.0}, height: 100)
    blue = fn image -> image |> Image.average!() |> Enum.at(2) end
    assert blue.(corner) > blue.(other) + 20
  end
end
