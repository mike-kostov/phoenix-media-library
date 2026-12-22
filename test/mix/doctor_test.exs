defmodule Mix.Tasks.PhxMediaLibrary.DoctorTest do
  use PhxMediaLibrary.DataCase, async: false

  import PhxMediaLibrary.Fixtures

  alias Mix.Tasks.PhxMediaLibrary.Doctor

  alias PhxMediaLibrary.{
    Config,
    Health,
    ImageProcessor,
    Media,
    PathGenerator,
    Pipeline,
    StorageWrapper
  }

  alias PhxMediaLibrary.TestRepo, as: Repo

  @moduletag :db

  setup do
    restore_env_on_exit(:async_processor)
    restore_env_on_exit(:file_naming)

    Application.put_env(
      :phx_media_library,
      :async_processor,
      PhxMediaLibrary.AsyncProcessor.Inline
    )

    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

    png = create_temp_image(format: :png, width: 400, height: 300)
    on_exit(fn -> File.rm(png) end)
    %{png: png}
  end

  defp restore_env_on_exit(key) do
    previous = Application.fetch_env(:phx_media_library, key)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:phx_media_library, key, value)
        :error -> Application.delete_env(:phx_media_library, key)
      end
    end)
  end

  defp add(png, collection, filename \\ "Summer Dress.png") do
    {:ok, media} =
      create_test_post()
      |> PhxMediaLibrary.add(png)
      |> PhxMediaLibrary.using_filename(filename)
      |> PhxMediaLibrary.to_collection(collection, disk: :local)

    media = Repo.reload!(media)
    on_exit(fn -> if m = Repo.get(Media, media.id), do: Media.delete_files(m) end)
    media
  end

  # The doctor also checks orphans; parents here are plain structs.
  defp doctor(args), do: Doctor.run(args ++ ["--skip-orphans"])

  defp output do
    Stream.repeatedly(fn ->
      receive do
        {:mix_shell, :info, [line]} -> line
      after
        0 -> nil
      end
    end)
    |> Enum.take_while(& &1)
    |> Enum.join("\n")
  end

  defp exists?(media, path), do: StorageWrapper.exists?(Config.storage_adapter(media.disk), path)

  test "reports without changing anything", %{png: png} do
    media = add(png, :images)
    {:ok, media} = media |> Ecto.Changeset.change(metadata: %{}) |> Repo.update()

    doctor([])

    assert output() =~ "Missing metadata: 1"
    assert Repo.reload!(media).metadata == %{}
  end

  test "--reextract repairs metadata lost to the EXIF bug", %{png: png} do
    media = add(png, :images)
    {:ok, _} = media |> Ecto.Changeset.change(metadata: %{}) |> Repo.update()

    doctor(["--reextract", "--yes"])

    assert Repo.reload!(media).metadata["width"] == 400
  end

  test "--regenerate creates missing conversions", %{png: png} do
    media = add(png, :images)
    thumb = PathGenerator.relative_path(media, :thumb)
    StorageWrapper.delete(Config.storage_adapter(:local), thumb)
    assert {:missing_conversions, ["thumb"]} in Health.check(media)

    doctor(["--regenerate", "--yes"])

    assert exists?(media, thumb)
    refute Enum.any?(Health.check(Repo.reload!(media)), &match?({:missing_conversions, _}, &1))
  end

  test "--rename moves every file of pre-0.9 media and keeps it working", %{png: png} do
    # Store under :slug, then switch the app to :semantic, as an upgrade would.
    Application.put_env(:phx_media_library, :file_naming, :slug)
    media = add(png, :responsive_webp)
    old_paths = Media.owned_paths(media)
    assert media.file_name == "summer-dress.png"
    assert length(old_paths) > 3

    Application.put_env(:phx_media_library, :file_naming, :semantic)
    assert :needs_rename in Health.check(media)

    doctor(["--rename", "--yes"])

    renamed = Repo.reload!(media)
    # "_" separates the parts, so the collection's own "_" becomes "-".
    assert renamed.file_name == "posts_#{media.mediable_id}_responsive-webp_#{media.uuid}.png"
    assert renamed.custom_properties["webp"] =~ "posts_"

    new_paths = Media.owned_paths(renamed)
    assert Enum.all?(new_paths, &exists?(renamed, &1))
    assert Enum.all?(old_paths -- new_paths, &(not exists?(renamed, &1)))
    assert Health.check(renamed) == []
  end

  test "renaming media from before file naming records its original name" do
    media = create_media(disk: "memory", file_name: "Summer Photo.JPG", mime_type: "image/jpeg")
    storage = Config.storage_adapter(:memory)
    :ok = StorageWrapper.put(storage, PathGenerator.relative_path(media, nil), "jpeg")

    assert {:ok, renamed} = Pipeline.rename(media)
    assert renamed.metadata["original_file_name"] == "Summer Photo.JPG"
    assert Media.alt_text(renamed) == "Summer Photo"
    assert StorageWrapper.exists?(storage, PathGenerator.relative_path(renamed, nil))
    refute StorageWrapper.exists?(storage, PathGenerator.relative_path(media, nil))
    assert {:skip, :already_named} = Pipeline.rename(renamed)

    Media.delete_files(renamed)
  end

  test "--dry-run shows the plan and changes nothing", %{png: png} do
    Application.put_env(:phx_media_library, :file_naming, :slug)
    media = add(png, :images)
    Application.put_env(:phx_media_library, :file_naming, :semantic)

    doctor(["--rename", "--dry-run"])

    assert output() =~ "Repair: Not named by file_naming: 1"
    assert Repo.reload!(media).file_name == media.file_name
  end

  test "answering no to the prompt changes nothing", %{png: png} do
    media = add(png, :images)
    {:ok, _} = media |> Ecto.Changeset.change(metadata: %{}) |> Repo.update()

    send(self(), {:mix_shell_input, :yes?, false})
    doctor(["--reextract"])

    assert Repo.reload!(media).metadata == %{}
  end

  test "--rebuild --only webp regenerates WebP that is present", %{png: png} do
    media = add(png, :webp_photos)
    webp = media.custom_properties["webp"]
    StorageWrapper.put(Config.storage_adapter(:local), webp, "stale")

    doctor(["--rebuild", "--only", "webp", "--yes"])

    {:ok, content} = StorageWrapper.get(Config.storage_adapter(:local), webp)
    refute content == "stale"
  end

  test "--rebuild --only metadata or videos extracts it again", %{png: png} do
    image = add(png, :images)
    video = create_temp_file(<<0, 0, 0, 24, "ftypisom", 0, 0, 2, 0, "isomiso2">>, "clip.mp4")
    on_exit(fn -> File.rm(video) end)

    {:ok, video} =
      create_test_post()
      |> PhxMediaLibrary.add(video)
      |> PhxMediaLibrary.to_collection(:images, disk: :local)

    for media <- [image, video] do
      metadata = Map.merge(media.metadata, %{"format" => "stale"})
      {:ok, _} = media |> Ecto.Changeset.change(metadata: metadata) |> Repo.update()
    end

    doctor(["--rebuild", "--only", "metadata", "--yes"])

    assert output() =~ "Rebuild metadata: 1"
    assert Repo.reload!(image).metadata["format"] == "png"
    assert Repo.reload!(video).metadata["format"] == "stale"

    # Without FFmpeg it can't be done, and the doctor says so.
    restore_env_on_exit(:video_processor)
    Application.put_env(:phx_media_library, :video_processor, PhxMediaLibrary.VideoProcessor.Null)
    doctor(["--rebuild", "--only", "videos", "--yes"])
    assert output() =~ "1 failed"

    defmodule Probe do
      @behaviour PhxMediaLibrary.VideoProcessor
      @impl true
      def available?, do: true
      @impl true
      def extract_metadata(_path), do: {:ok, %{"width" => 720, "height" => 1280}}
      @impl true
      def extract_poster(_path, _offset), do: {:error, :none}
    end

    Application.put_env(:phx_media_library, :video_processor, Probe)
    doctor(["--rebuild", "--only", "videos", "--yes"])
    assert %{"format" => "mp4", "width" => 720} = Repo.reload!(video).metadata
  end

  test "--regenerate creates a missing AVIF", %{png: png} do
    media = add(png, :avif_photos)
    avif = media.custom_properties["avif"]
    StorageWrapper.delete(Config.storage_adapter(:local), avif)
    assert :missing_avif in Health.check(media)

    doctor(["--regenerate", "--yes"])

    assert exists?(media, avif)
    refute :missing_avif in Health.check(Repo.reload!(media))
  end

  test "--rebuild --only avif regenerates AVIF that is present", %{png: png} do
    media = add(png, :avif_photos)
    avif = media.custom_properties["avif"]
    StorageWrapper.put(Config.storage_adapter(:local), avif, "stale")

    doctor(["--rebuild", "--only", "avif", "--yes"])

    {:ok, content} = StorageWrapper.get(Config.storage_adapter(:local), avif)
    refute content == "stale"
  end

  test "--rename moves the AVIF", %{png: png} do
    Application.put_env(:phx_media_library, :file_naming, :slug)
    media = add(png, :avif_photos)
    old_avif = media.custom_properties["avif"]
    Application.put_env(:phx_media_library, :file_naming, :semantic)

    doctor(["--rename", "--yes"])

    renamed = Repo.reload!(media)
    assert renamed.custom_properties["avif"] =~ ~r/posts_.*\.avif$/
    assert exists?(renamed, renamed.custom_properties["avif"])
    refute exists?(renamed, old_avif)
    assert Health.check(renamed) == []
  end

  test "--regenerate makes the placeholder of media uploaded before them", %{png: png} do
    media = add(png, :images)
    responsive = Map.update!(media.responsive_images, "original", &Map.delete(&1, "placeholder"))
    {:ok, media} = media |> Ecto.Changeset.change(responsive_images: responsive) |> Repo.update()
    assert :missing_placeholder in Health.check(media)

    doctor(["--regenerate", "--yes"])

    repaired = Repo.reload!(media)
    assert %{"data_uri" => _} = repaired.responsive_images["original"]["placeholder"]
    refute :missing_placeholder in Health.check(repaired)
  end

  test "--id checks and repairs only that media", %{png: png} do
    target = add(png, :images)
    other = add(png, :images)

    for media <- [target, other],
        do:
          StorageWrapper.delete(
            Config.storage_adapter(:local),
            PathGenerator.relative_path(media, :thumb)
          )

    doctor(["--id", target.id, "--regenerate", "--yes"])

    assert output() =~ "Checking 1 media item(s)"
    assert exists?(target, PathGenerator.relative_path(target, :thumb))
    refute exists?(other, PathGenerator.relative_path(other, :thumb))
  end

  test "--id with an unknown or invalid ID says so" do
    unknown = Ecto.UUID.generate()

    assert_raise Mix.Error, ~r/No media with ID #{unknown}/, fn -> doctor(["--id", unknown]) end
    assert_raise Mix.Error, ~r/--id must be a media UUID/, fn -> doctor(["--id", "42"]) end
  end

  defp put_placeholder(media, placeholder) do
    responsive =
      Map.put(media.responsive_images || %{}, "original", %{"placeholder" => placeholder})

    media |> Ecto.Changeset.change(responsive_images: responsive) |> Repo.update!()
  end

  test "--regenerate replaces a 0.8 placeholder (JPEG with metadata)", %{png: png} do
    media =
      put_placeholder(add(png, :images), %{
        "data_uri" => "data:image/jpeg;base64,/9j/4AAQ",
        "width" => 32,
        "height" => 24
      })

    assert :outdated_placeholder in Health.check(media)

    doctor(["--regenerate", "--yes"])

    assert %{"data_uri" => "data:image/webp;base64," <> _} =
             Repo.reload!(media).responsive_images["original"]["placeholder"]
  end

  test "--regenerate removes a blur placeholder from an image with transparency" do
    {:ok, image} = Image.new(40, 30, color: [255, 0, 0, 0])
    cutout = Path.join(System.tmp_dir!(), "cutout_#{System.unique_integer([:positive])}.png")
    Image.write!(image, cutout)
    on_exit(fn -> File.rm(cutout) end)

    # As made before transparency was detected: the blur keeps the alpha.
    {:ok, tiny} = ImageProcessor.Image.tiny_placeholder(image, 32)
    old = %{"data_uri" => tiny.data_uri, "width" => tiny.width, "height" => tiny.height}
    media = put_placeholder(add(cutout, :images), old)
    assert :outdated_placeholder in Health.check(media)

    doctor(["--regenerate", "--yes"])

    repaired = Repo.reload!(media)
    assert repaired.responsive_images["original"]["placeholder"] == %{"none" => "transparent"}
    assert Health.check(repaired) == []
  end

  test "--rebuild --only placeholders remakes them at the current size", %{png: png} do
    restore_env_on_exit(:placeholder)
    media = add(png, :images)
    assert media.responsive_images["original"]["placeholder"]["width"] == 32

    Application.put_env(:phx_media_library, :placeholder, size: 16)
    doctor(["--rebuild", "--only", "placeholders", "--yes"])

    assert Repo.reload!(media).responsive_images["original"]["placeholder"]["width"] == 16
  end

  test "--strict exits with status 1 when errors are found" do
    create_media(disk: "local")
    assert catch_exit(doctor(["--strict"])) == {:shutdown, 1}
  end
end
