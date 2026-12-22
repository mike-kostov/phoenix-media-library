defmodule PhxMediaLibrary.TempFilesTest do
  # Temporary files hold what users upload. On a server shared with other
  # accounts, only the app's own may read them.
  use PhxMediaLibrary.DataCase, async: false

  import Bitwise
  import PhxMediaLibrary.Fixtures

  alias PhxMediaLibrary.{Config, Downloader, LocalSource, StorageWrapper, TempFiles, Webp}

  defmodule PageRenderer do
    @behaviour PhxMediaLibrary.DocumentRenderer

    @impl true
    def available?, do: true

    @impl true
    def render_first_page(_source, destination, _opts), do: File.write(destination, "page")
  end

  defmodule RaisingStorage do
    def put(_path, _content, _opts), do: raise("storage is down")
  end

  defmodule RaisingProcessor do
    def open(path), do: {:ok, path}

    def save(_image, path, _opts) do
      File.write!(path, "half an image")
      raise "no encoder"
    end
  end

  # The permission checks prove something only where new files are open to
  # others by default (umask 022, as on most systems).
  setup do
    %{tmp: private_tmp_dir()}
  end

  # What others could open: entries of the temporary folder with any
  # permission for the group or for everyone.
  defp open_to_others(tmp) do
    for name <- File.ls!(tmp), (File.stat!(Path.join(tmp, name)).mode &&& 0o077) != 0, do: name
  end

  describe "files made while processing" do
    @describetag :db

    test "are closed to other users, from the source to the last variant", %{tmp: tmp} do
      test_pid = self()

      # Each file is stored while its temporary copy still exists.
      :telemetry.attach(
        {__MODULE__, test_pid},
        [:phx_media_library, :storage, :start],
        fn _event, _measurements, %{operation: operation}, _config ->
          if self() == test_pid,
            do: send(test_pid, {operation, length(File.ls!(tmp)), open_to_others(tmp)})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach({__MODULE__, test_pid}) end)
      jpeg = create_photo_with_profile(1_000, 700)
      on_exit(fn -> File.rm(jpeg) end)
      content = File.read!(jpeg)
      File.rm!(jpeg)

      assert {:ok, media} =
               create_test_post()
               |> PhxMediaLibrary.add({:binary, content, "photo.jpg"})
               |> PhxMediaLibrary.to_collection(:avif_responsive, disk: :memory)

      refute match?({:error, _}, PhxMediaLibrary.Conversions.process(media, conversions(media)))

      seen = drain()
      assert Enum.any?(seen, fn {_operation, files, _open} -> files > 1 end)
      assert Enum.flat_map(seen, &elem(&1, 2)) == []
      assert File.ls!(tmp) == []
    end

    # A web server that runs as another user has to read these.
    test "don't pass their permissions on to stored files", %{tmp: tmp} do
      usual = Path.join(tmp, "usual")
      File.write!(usual, "")

      assert {:ok, media} =
               create_test_post()
               |> PhxMediaLibrary.add({:binary, "hello", "notes.txt"})
               |> PhxMediaLibrary.to_collection(:documents, disk: :local)

      on_exit(fn -> PhxMediaLibrary.Media.delete_files(media) end)
      LocalSource.with_path(media, nil, &assert(File.stat!(&1).mode == File.stat!(usual).mode))
    end
  end

  test "a copy fetched from storage is closed to other users", %{tmp: tmp} do
    storage = Config.storage_adapter(:memory)
    :ok = StorageWrapper.put(storage, "temp_files/a.txt", "secret")
    media = %PhxMediaLibrary.Media{disk: "memory"}

    LocalSource.with_stored_path(media, "temp_files/a.txt", fn path ->
      assert File.read!(path) == "secret"
      assert Path.extname(path) == ".txt"
      assert [_] = File.ls!(tmp)
      assert open_to_others(tmp) == []
    end)

    assert File.ls!(tmp) == []
  end

  test "the page of a PDF is closed to other users", %{tmp: tmp} do
    previous = Application.fetch_env(:phx_media_library, :document_renderer)
    Application.put_env(:phx_media_library, :document_renderer, PageRenderer)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:phx_media_library, :document_renderer, value)
        :error -> Application.delete_env(:phx_media_library, :document_renderer)
      end
    end)

    LocalSource.as_image("any.pdf", "application/pdf", fn path ->
      assert File.read!(path) == "page"
      assert Path.extname(path) == ".png"
      assert open_to_others(tmp) == []
    end)

    assert File.ls!(tmp) == []
  end

  test "a download is closed to other users, and one delete removes it", %{tmp: tmp} do
    plug = fn conn -> Plug.Conn.send_resp(conn, 200, "secret") end

    assert {:ok, info} =
             Downloader.download("http://93.184.215.14/a.txt", req_options: [plug: plug])

    assert File.read!(info.path) == "secret"
    assert [_] = File.ls!(tmp)
    assert open_to_others(tmp) == []

    File.rm!(info.path)
    assert File.ls!(tmp) == []
  end

  test "a storage that raises leaves no WebP behind", %{tmp: tmp} do
    {:ok, image} = Image.new(20, 20, color: :red)
    source = Path.join(tmp, "source.png")
    Image.write!(image, source)
    storage = %StorageWrapper{adapter: RaisingStorage, config: []}

    assert_raise RuntimeError, "storage is down", fn ->
      Webp.transcode(source, :webp, [], storage, "a.webp")
    end

    assert File.ls!(tmp) == ["source.png"]
  end

  test "a processor that raises leaves nothing behind", %{tmp: tmp} do
    previous = Application.fetch_env(:phx_media_library, :image_processor)
    Application.put_env(:phx_media_library, :image_processor, RaisingProcessor)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:phx_media_library, :image_processor, value)
        :error -> Application.delete_env(:phx_media_library, :image_processor)
      end
    end)

    storage = Config.storage_adapter(:memory)

    assert_raise RuntimeError, "no encoder", fn ->
      Webp.transcode("any.png", :webp, [], storage, "a.webp")
    end

    assert File.ls!(tmp) == []
  end

  test "a download that raises leaves nothing behind", %{tmp: tmp} do
    # The URL can come from a user.
    assert catch_error(Downloader.download(<<"http://", 0xFF, 0xFE, "/a">>))

    plug = fn _conn -> raise "request failed" end
    opts = [req_options: [plug: plug]]
    assert catch_error(Downloader.download("http://93.184.215.14/a.txt", opts))
    assert File.ls!(tmp) == []
  end

  @tag :db
  test "a stream that exits and a name that raises leave nothing behind", %{tmp: tmp} do
    post = create_test_post()
    add = &(post |> PhxMediaLibrary.add(&1) |> PhxMediaLibrary.to_collection(:documents))
    exiting = Stream.map(["secret", :stop], &if(&1 == :stop, do: exit(:timeout), else: &1))

    assert catch_exit(add.({:stream, exiting, "notes.txt"})) == :timeout
    assert catch_error(add.({:binary, "secret", <<"n", 0xFF, ".txt">>}))
    assert File.ls!(tmp) == []
  end

  describe "with_dir/1" do
    test "gives a folder of its own, removed when the function raises", %{tmp: tmp} do
      assert TempFiles.with_dir(fn dir ->
               assert (File.stat!(dir).mode &&& 0o777) == 0o700
               assert Path.basename(dir) =~ ~r/^phx_media_[\w-]{16}$/
               File.write!(Path.join(dir, "a"), "a")
               :done
             end) == :done

      assert_raise RuntimeError, fn ->
        TempFiles.with_dir(fn dir ->
          File.write!(Path.join(dir, "a"), "a")
          raise "boom"
        end)
      end

      assert File.ls!(tmp) == []
    end
  end

  defp conversions(media), do: PhxMediaLibrary.Model.conversions(media, :avif_responsive)

  defp drain do
    receive do
      {operation, files, open} -> [{operation, files, open} | drain()]
    after
      0 -> []
    end
  end
end
