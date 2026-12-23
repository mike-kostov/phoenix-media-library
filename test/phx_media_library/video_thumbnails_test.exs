defmodule PhxMediaLibrary.VideoThumbnailsTest do
  use PhxMediaLibrary.DataCase, async: false

  import Phoenix.LiveViewTest, only: [render_component: 2]
  import PhxMediaLibrary.Fixtures

  alias PhxMediaLibrary.{
    Components,
    Config,
    Conversion,
    Conversions,
    Doctor,
    Health,
    Media,
    PathGenerator,
    Pipeline,
    RecordingAsyncProcessor,
    StorageWrapper
  }

  @moduletag :db

  # A 640x360 frame, grey with a red square at the far left.
  defmodule FakeVideoProcessor do
    @moduledoc false
    @behaviour PhxMediaLibrary.VideoProcessor

    @impl true
    def available?, do: true

    @impl true
    def extract_metadata(_path),
      do: {:ok, %{"duration" => 12.0, "width" => 640, "height" => 360, "type" => "video"}}

    @impl true
    def extract_poster(_path, _offset) do
      case Application.get_env(:phx_media_library, __MODULE__) do
        nil ->
          {:ok, frame} = Image.new(640, 360, color: [200, 200, 200])
          {:ok, subject} = Image.new(100, 100, color: [220, 30, 30])
          {:ok, frame} = Image.compose(frame, subject, x: 0, y: 130)
          Image.write(frame, :memory, suffix: ".jpg")

        error ->
          error
      end
    end
  end

  setup do
    put_env(:video_processor, FakeVideoProcessor)

    video =
      create_temp_file(
        <<0, 0, 0, 24, "ftypisom", 0, 0, 2, 0, "isomiso2">> <> :binary.copy("x", 64),
        "clip.mp4"
      )

    on_exit(fn -> File.rm(video) end)
    %{video: video}
  end

  defp put_env(key, value) do
    previous = Application.fetch_env(:phx_media_library, key)
    Application.put_env(:phx_media_library, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:phx_media_library, key, value)
        :error -> Application.delete_env(:phx_media_library, key)
      end
    end)
  end

  defp add(video, collection \\ :images, opts \\ [disk: :local]) do
    {:ok, media} =
      create_test_post()
      |> PhxMediaLibrary.add(video)
      |> PhxMediaLibrary.to_collection(collection, opts)

    on_exit(fn -> Media.delete_files(TestRepo.get(Media, media.id) || media) end)
    TestRepo.reload!(media)
  end

  defp stored(media, conversion),
    do: media |> PathGenerator.full_path(conversion) |> File.read!() |> Image.from_binary!()

  defp all_stored?(media) do
    Enum.all?(Media.owned_files(media), fn {disk, path} ->
      disk |> Config.storage_adapter() |> StorageWrapper.exists?(path)
    end)
  end

  test "a video gets its conversions and a placeholder from its poster", %{video: video} do
    media = add(video)

    assert media.mime_type == "video/mp4"
    assert PhxMediaLibrary.url(media) =~ ~r/\.mp4$/
    assert PhxMediaLibrary.poster_url(media) =~ ~r/poster\.jpg$/
    assert media.generated_conversions["thumb"] == "webp"
    assert PhxMediaLibrary.url(media, :thumb) =~ ~r/_thumb\.webp$/

    thumb = stored(media, :thumb)
    assert {Image.width(thumb), Image.height(thumb)} == {150, 150}
    preview = stored(media, :preview)
    assert {Image.width(preview), Image.height(preview)} == {800, 450}

    assert get_in(media.responsive_images, ["original", "placeholder", "data_uri"])
    refute get_in(media.responsive_images, ["original", "widths"])
    refute Map.has_key?(media.custom_properties, "webp")
    assert Media.processing_status(media) == :done
    assert all_stored?(media)
  end

  test "in the collection's formats, with responsive sizes", %{video: video} do
    media = add(video, :any_image)
    assert media.generated_conversions["preview"] == ["avif", "webp"]
    assert PhxMediaLibrary.srcset(media, :preview) =~ "160w"
    assert PhxMediaLibrary.srcset(media) == nil
    assert all_stored?(media)

    :ok = Conversions.process_single(media, Conversion.new(:still, width: 100, format: :original))
    media = TestRepo.reload!(media)
    assert media.generated_conversions["still"] == "jpg"
    assert <<0xFF, 0xD8, _::binary>> = File.read!(PathGenerator.full_path(media, :still))
  end

  test "the job is queued with the upload", %{video: video} do
    put_env(:async_processor, RecordingAsyncProcessor)
    RecordingAsyncProcessor.record_to(self())
    media = add(video)
    id = media.id
    assert_received {:process_async, ^id, [:thumb, :preview, :banner]}
    assert Media.processing_status(media) == :queued
  end

  test "without a frame there are none, and nothing is queued", %{video: video} do
    put_env(FakeVideoProcessor, {:error, :empty_poster_frame})
    put_env(:async_processor, RecordingAsyncProcessor)
    RecordingAsyncProcessor.record_to(self())

    media = add(video)
    refute_received {:process_async, _, _}
    assert media.generated_conversions == %{}
    assert Media.processing_status(media) == :done
    assert Health.check(media) == []
  end

  test "without a video processor the upload is as before", %{video: video} do
    put_env(:video_processor, PhxMediaLibrary.VideoProcessor.Null)
    media = add(video)
    assert media.generated_conversions == %{}
    assert media.responsive_images == %{}
    assert Media.processing_status(media) == :done
    assert Health.check(media) == []
  end

  test "imports, copies and moves", %{video: video} do
    post = create_test_post()

    {:ok, %{inserted: 1}} =
      PhxMediaLibrary.import_media([%{model: post, collection: :images, source: video}],
        disk: :local
      )

    imported = PhxMediaLibrary.get_first_media(post, :images)
    on_exit(fn -> Media.delete_files(imported) end)
    assert PhxMediaLibrary.poster_url(imported)
    assert Media.has_conversion?(imported, :thumb)
    assert all_stored?(imported)

    {:ok, copy} = PhxMediaLibrary.copy_media(imported, post, :gallery, disk: :local)
    copy = TestRepo.reload!(copy)
    on_exit(fn -> Media.delete_files(copy) end)
    assert Media.has_conversion?(copy, :thumb)
    assert all_stored?(copy)
  end

  test "a failed import leaves no files", %{video: video} do
    defmodule RaisingVideoProcessor do
      def available?, do: true
      def extract_metadata(_path), do: {:ok, %{}}
      def extract_poster(_path, _offset), do: raise("no frames today")
    end

    put_env(:video_processor, RaisingVideoProcessor)
    files = fn -> Path.wildcard("priv/static/uploads/**/*.mp4") end
    before = files.()
    entry = %{model: create_test_post(), collection: :images, source: video}

    assert {:ok, %{inserted: 0, failed: [{_, {:exception, "no frames today"}}]}} =
             PhxMediaLibrary.import_media([entry], disk: :local)

    assert files.() == before

    # As when a process the video processor calls has died.
    defmodule ExitingVideoProcessor do
      def available?, do: true
      def extract_metadata(_path), do: {:ok, %{}}
      def extract_poster(_path, _offset), do: exit(:noproc)
    end

    put_env(:video_processor, ExitingVideoProcessor)

    # Entries run in tasks linked to the caller, which goes down with them.
    {_pid, ref} =
      spawn_monitor(fn -> PhxMediaLibrary.import_media([entry], disk: :local) end)

    assert_receive {:DOWN, ^ref, :process, _pid, :noproc}, 5_000
    assert files.() == before
  end

  # Both are in responsive_images["poster"].
  test "a conversion called :poster leaves the poster alone", %{video: video} do
    media = add(video, :any_image)
    conversion = Conversion.new(:poster, width: 400, height: 400, fit: :cover)
    :ok = Conversions.process(media, [conversion])
    media = TestRepo.reload!(media)

    assert PhxMediaLibrary.poster_url(media) =~ ~r/poster\.jpg$/
    assert {:ok, media} = Pipeline.poster(media)
    assert PhxMediaLibrary.srcset(media, :poster) =~ "160w"
    assert all_stored?(media)
  end

  describe "the doctor" do
    test "finds and makes what a video is missing", %{video: video} do
      media = add(video)
      assert Health.check(media) == []
      File.rm!(PathGenerator.full_path(media, :thumb))

      assert {:ok, %{counts: %{missing_conversions: 1}}} = Doctor.check(id: media.id)
      assert {:ok, %{done: 1}} = Doctor.repair(id: media.id, repairs: [:missing_conversions])
      assert all_stored?(media)
    end

    test "makes them for videos stored before 0.11", %{video: video} do
      media = add(video)
      poster = media.responsive_images["poster"]
      Media.delete_stored(for {_, p} = file <- Media.owned_files(media), p =~ "webp", do: file)

      {:ok, old} =
        Media.save_changes(media,
          generated_conversions: %{},
          responsive_images: %{"poster" => Map.put(poster, "url", "/old/poster.jpg")}
        )

      assert [{:missing_conversions, _}, :missing_placeholder] = Health.check(old)

      assert {:ok, %{failed: 0}} =
               Doctor.repair(
                 id: old.id,
                 repairs: [:missing_conversions, :missing_placeholder]
               )

      now = TestRepo.reload!(old)
      assert Health.check(now) == []
      assert Media.has_conversion?(now, :thumb)
    end

    test "--rebuild --only videos makes a poster, then conversions can follow", %{video: video} do
      put_env(FakeVideoProcessor, {:error, :no_ffmpeg_yet})
      media = add(video)
      assert PhxMediaLibrary.poster_url(media) == nil
      Application.delete_env(:phx_media_library, FakeVideoProcessor)

      assert {:ok, %{failed: 0}} =
               Doctor.repair(id: media.id, rebuild: [:videos, :conversions])

      media = TestRepo.reload!(media)
      assert PhxMediaLibrary.poster_url(media)
      assert Media.has_conversion?(media, :thumb)
      assert all_stored?(media)
    end

    test "counts videos and PDFs in what a rebuild makes", %{video: video} do
      media = add(video)
      parent = self()
      io = %{info: &send(parent, {:line, &1}), yes?: fn _ -> false end}
      dry_run = &Doctor.CLI.run(["--id", &1, "--rebuild", "--dry-run", "--only", &2], io)

      {:ok, 0} = dry_run.(media.id, "webp,conversions")
      assert_received {:line, "  Rebuild conversions: 1"}
      refute_received {:line, "  Rebuild webp:" <> _}

      # :videos makes the poster the others need.
      put_env(FakeVideoProcessor, {:error, :no_frame})
      {:ok, 0} = dry_run.(add(video).id, "conversions,videos")
      assert_received {:line, "  Rebuild videos: 1"}
      assert_received {:line, "  Rebuild conversions: 1"}
      {:ok, 0} = dry_run.(add(video).id, "conversions")
      refute_received {:line, "  Rebuild conversions: 1"}
    end

    test "makes a poster that is lost, and what is made from it", %{video: video} do
      media = add(video)
      File.rm!(PathGenerator.full_path(%{media | file_name: "poster.jpg"}, nil))
      File.rm!(PathGenerator.full_path(media, :thumb))
      assert [:missing_poster, {:missing_conversions, ["thumb"]}] = Health.check(media)

      assert {:ok, %{done: 2, failed: 0}} =
               Doctor.repair(id: media.id, repairs: [:missing_conversions, :missing_poster])

      assert all_stored?(TestRepo.reload!(media))
    end

    test "reads the metadata of a video sent straight to storage", %{video: video} do
      post = create_test_post()
      path = "posts/#{post.id}/#{Ecto.UUID.generate()}/clip.mp4"
      :ok = "memory" |> Config.storage_adapter() |> StorageWrapper.put(path, File.read!(video))

      {:ok, media} =
        PhxMediaLibrary.complete_external_upload(post, :images, path,
          filename: "clip.mp4",
          disk: :memory
        )

      assert Media.processing_status(media) == :done
      assert PhxMediaLibrary.poster_url(media) == nil

      {:ok, %{failed: 0}} =
        Doctor.repair(id: media.id, rebuild: [:videos, :conversions, :placeholders])

      media = TestRepo.reload!(media)
      assert media.metadata["duration"] == 12.0
      assert Media.has_conversion?(media, :thumb)
      assert all_stored?(media)
    end

    test "makes the poster also when the metadata can't be read", %{video: video} do
      put_env(FakeVideoProcessor, {:error, :no_ffmpeg_yet})
      media = add(video)
      Application.delete_env(:phx_media_library, FakeVideoProcessor)

      defmodule FailingExtractor do
        def extract(_path, _mime_type, _opts), do: {:error, :broken}
      end

      put_env(:metadata_extractor, FailingExtractor)

      assert {:ok, %{failed: 1, failures: [%{reason: :metadata_unavailable}]}} =
               Doctor.repair(id: media.id, rebuild: [:videos])

      assert PhxMediaLibrary.poster_url(TestRepo.reload!(media))
    end

    test "a video whose file is gone isn't measured from its poster", %{video: video} do
      media = add(video)
      File.rm!(PathGenerator.full_path(media, nil))
      assert {:error, _} = Pipeline.metadata(media)
    end
  end

  test "a focal point, and conversions on another disk", %{video: video} do
    media = add(video, :split_disks, [])
    assert Media.conversions_disk(media) == "memory"
    assert all_stored?(media)

    media = add(video)

    red = fn image ->
      [r, g | _] = Image.average!(image)
      r - g
    end

    assert red.(stored(media, :thumb)) < 5
    {:ok, media} = PhxMediaLibrary.set_focal_point(media, {0.0, 0.5})
    assert red.(stored(media, :thumb)) > 10
  end

  test "the gallery shows the thumbnail", %{video: video} do
    html =
      render_component(&Components.media_gallery/1,
        id: "g",
        media: [{"m", add(video)}],
        conversion: :thumb
      )

    assert html =~ ~r/<img[^>]+_thumb\.webp/
  end
end
