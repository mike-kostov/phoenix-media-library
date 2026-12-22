defmodule PhxMediaLibrary.ReuseJobFilesTest do
  # Spec 04: uploads and jobs don't download what they have just stored.
  use PhxMediaLibrary.DataCase, async: false

  import PhxMediaLibrary.Fixtures

  alias PhxMediaLibrary.{Conversion, Conversions, Media, Model, RecordingAsyncProcessor}

  # A path generator that tells conversions apart by folder, not file name.
  defmodule FolderPerConversion do
    @behaviour PhxMediaLibrary.PathGenerator

    @impl true
    def relative_path(media, conversion) do
      folder = if conversion, do: to_string(conversion), else: "original"
      Path.join([media.mediable_type, media.mediable_id, media.uuid, folder, media.file_name])
    end

    @impl true
    def for_new_media(attrs) do
      Path.join([
        attrs.mediable_type,
        to_string(attrs.mediable_id),
        attrs.uuid,
        "original",
        attrs.file_name
      ])
    end
  end

  @moduletag :db

  setup do
    previous =
      for key <- [:async_processor, :path_generator, :document_renderer],
          do: {key, Application.fetch_env(:phx_media_library, key)}

    Application.put_env(:phx_media_library, :async_processor, RecordingAsyncProcessor)
    RecordingAsyncProcessor.record_to(self())
    jpeg = create_photo_with_profile(1_000, 700)
    tmp = private_tmp_dir()
    test_pid = self()

    # Reads and writes are seen on any disk through the storage events.
    :telemetry.attach(
      {__MODULE__, test_pid},
      [:phx_media_library, :storage, :stop],
      fn _event, _measurements, %{operation: operation, path: path}, _config ->
        if self() == test_pid, do: send(test_pid, {operation, path})
      end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach({__MODULE__, test_pid})
      File.rm(jpeg)

      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:phx_media_library, key, value)
          :error -> Application.delete_env(:phx_media_library, key)
        end
      end
    end)

    %{jpeg: jpeg, tmp: tmp, post: create_test_post()}
  end

  # Other tests leave files in the system's.
  defp private_tmp_dir do
    previous = System.get_env("TMPDIR")
    dir = Path.join(System.tmp_dir!(), "reuse_job_files_#{Ecto.UUID.generate()}")
    File.mkdir!(dir)
    System.put_env("TMPDIR", dir)

    on_exit(fn ->
      if previous, do: System.put_env("TMPDIR", previous), else: System.delete_env("TMPDIR")
      File.rm_rf!(dir)
    end)

    dir
  end

  defp add(post, path, collection) do
    {:ok, media} =
      post
      |> PhxMediaLibrary.add(path)
      |> PhxMediaLibrary.to_collection(collection, disk: :memory)

    media
  end

  defp process(media) do
    :ok = Conversions.process(media, Model.conversions(media, media.collection_name))
    TestRepo.reload!(media)
  end

  defp reads do
    receive do
      {operation, path} when operation in [:get, :exists?] -> [{operation, path} | reads()]
      {operation, _path} when operation in [:put, :delete] -> reads()
    after
      0 -> []
    end
  end

  test "an upload downloads nothing, and its job only the original", context do
    %{jpeg: jpeg, post: post, tmp: tmp} = context
    media = add(post, jpeg, :avif_responsive)
    assert reads() == []

    original = PhxMediaLibrary.PathGenerator.relative_path(media, nil)
    media = process(media)

    assert reads() == [exists?: original, get: original]
    assert File.ls!(tmp) == []

    # What the job reads locally: variants and a placeholder per conversion.
    assert PhxMediaLibrary.ResponsiveImages.formats(media, :preview) == ["avif", "webp"]
    assert get_in(media.responsive_images, ["original", "placeholder", "data_uri"])
    assert get_in(media.responsive_images, ["thumb", "placeholder", "data_uri"])
  end

  test "conversions with the same file name don't mix", %{jpeg: jpeg, post: post} do
    Application.put_env(:phx_media_library, :path_generator, FolderPerConversion)

    Application.put_env(
      :phx_media_library,
      :async_processor,
      PhxMediaLibrary.AsyncProcessor.Inline
    )

    media = post |> add(jpeg, :color_placeholder) |> TestRepo.reload!()

    # The thumb is cropped to a square and gets a placeholder of its own; the
    # preview has the original's shape and gets none.
    assert get_in(media.responsive_images, ["thumb", "placeholder", "color"])
    refute get_in(media.responsive_images, ["preview", "placeholder"])
  end

  @tag :pdftoppm
  test "a PDF's job downloads only the PDF", %{post: post, tmp: tmp} do
    renderer = PhxMediaLibrary.DocumentRenderer.Pdftoppm
    Application.put_env(:phx_media_library, :document_renderer, renderer)
    pdf = create_temp_pdf()
    media = add(post, pdf, :documents)
    File.rm!(pdf)
    assert reads() == []

    original = PhxMediaLibrary.PathGenerator.relative_path(media, nil)
    media = process(media)

    assert reads() == [exists?: original, get: original]
    assert File.ls!(tmp) == []
    assert media.generated_conversions["thumb"] == "webp"
    assert get_in(media.responsive_images, ["thumb", "placeholder", "data_uri"])
  end

  test "a conversion's name may have a slash", %{jpeg: jpeg, post: post} do
    media = add(post, jpeg, :images)
    conversion = %Conversion{name: :"card/small", width: 100, height: 100, fit: :cover}

    assert :ok = Conversions.process(media, [conversion])
    media = TestRepo.reload!(media)
    assert Map.has_key?(media.generated_conversions, "card/small")
    assert get_in(media.responsive_images, ["card/small", "placeholder", "data_uri"])
  end

  # Integers restart with the VM, so nodes sharing a folder would pick the
  # same names.
  test "jobs keep their files in folders with random names", %{jpeg: jpeg, tmp: tmp} = context do
    media = add(context.post, jpeg, :images)
    test_pid = self()

    :telemetry.attach(
      {__MODULE__, :folder, test_pid},
      [:phx_media_library, :conversion, :start],
      fn _event, _measurements, _metadata, _config ->
        if self() == test_pid, do: send(test_pid, {:folders, File.ls!(tmp)})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach({__MODULE__, :folder, test_pid}) end)
    process(media)

    assert_received {:folders, names}
    assert ["phx_media_job_" <> random] = Enum.filter(names, &(&1 =~ "phx_media_job_"))
    assert random =~ ~r/^[\w-]{16}$/
  end

  test "a job that fails leaves no temporary files", %{jpeg: jpeg, post: post, tmp: tmp} do
    media = add(post, jpeg, :images)
    processor = Application.fetch_env(:phx_media_library, :image_processor)

    on_exit(fn ->
      case processor do
        {:ok, value} -> Application.put_env(:phx_media_library, :image_processor, value)
        :error -> Application.delete_env(:phx_media_library, :image_processor)
      end
    end)

    Application.put_env(
      :phx_media_library,
      :image_processor,
      PhxMediaLibrary.FailingImageProcessor
    )

    broken = %Conversion{name: :broken, width: 100}
    conversions = [broken | Model.conversions(media, :images)]

    assert {:error, _reason} = Conversions.process(media, conversions)
    assert Media.processing_status(TestRepo.reload!(media)) == :failed
    assert File.ls!(tmp) == []
  end
end
