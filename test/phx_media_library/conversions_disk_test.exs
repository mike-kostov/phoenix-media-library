defmodule PhxMediaLibrary.ConversionsDiskTest do
  use PhxMediaLibrary.DataCase, async: false

  import PhxMediaLibrary.Fixtures

  alias PhxMediaLibrary.{
    Config,
    Conversions,
    Doctor,
    Health,
    Media,
    Model,
    PathGenerator,
    Pipeline,
    ResponsiveImages,
    StorageWrapper
  }

  alias PhxMediaLibrary.Storage.Memory

  @moduletag :db

  # In-memory disks, `place:` saying which are the same one. What `hook/2` sets
  # for a disk is called before each get and put: it does more, or returns an
  # error instead of :cont.
  defmodule HookedStorage do
    @moduledoc false
    def exists?(path, opts), do: Memory.exists?(at(path, opts))
    def url(path, opts), do: Memory.url(path, opts)
    def delete(path, opts), do: Memory.delete(at(path, opts))

    def get(path, opts),
      do: with(:cont <- called(:get, path, opts), do: Memory.get(at(path, opts)))

    def put(path, content, opts),
      do: with(:cont <- called(:put, path, opts), do: Memory.put(at(path, opts), content, []))

    defp at(path, opts), do: opts[:place] <> "/" <> path

    defp called(operation, path, opts),
      do: Process.get({:hook, opts[:name]}, &cont/2).(operation, path)

    defp cont(_operation, _path), do: :cont
  end

  setup do
    jpeg = create_temp_image(format: :jpg, width: 400, height: 300)
    on_exit(fn -> File.rm(jpeg) end)
    %{jpeg: jpeg}
  end

  defp add(jpeg, collection \\ :split_disks, opts \\ []) do
    {:ok, media} =
      create_test_post()
      |> PhxMediaLibrary.add(jpeg)
      |> PhxMediaLibrary.to_collection(collection, opts)

    on_exit(fn -> Media.delete_files(media) end)
    TestRepo.reload!(media)
  end

  defp on?(disk, path), do: disk |> Config.storage_adapter() |> StorageWrapper.exists?(path)

  # Every file is on its own disk and not on the other one.
  defp assert_stored(media) do
    files = Media.owned_files(media)

    for {disk, path} <- files do
      assert on?(disk, path), "#{path} isn't on #{disk}"
      refute on?(if(disk == "local", do: "memory", else: "local"), path)
    end

    files
  end

  defp with_env(key, value) do
    previous = Application.fetch_env(:phx_media_library, key)
    Application.put_env(:phx_media_library, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:phx_media_library, key, value)
        :error -> Application.delete_env(:phx_media_library, key)
      end
    end)
  end

  test "conversions and their sizes are on it, the rest with the original", %{jpeg: jpeg} do
    media = add(jpeg)
    assert media.disk == "local"
    assert Media.conversions_disk(media) == "memory"

    files = assert_stored(media)
    {conversions, full_size} = Enum.split_with(files, fn {disk, _} -> disk == "memory" end)

    assert Enum.all?(conversions, fn {_, path} -> path =~ ~r/_(thumb|preview)/ end)
    refute Enum.any?(full_size, fn {_, path} -> path =~ ~r/_(thumb|preview)/ end)
    assert {"local", PathGenerator.relative_path(media, nil)} in full_size
    assert {"local", media.custom_properties["webp"]} in full_size
    assert Enum.sort(Media.owned_paths(media)) == files |> Enum.map(&elem(&1, 1)) |> Enum.sort()
  end

  test "URLs, srcsets and local paths follow the files", %{jpeg: jpeg} do
    media = add(jpeg)

    assert PhxMediaLibrary.url(media) =~ ~r"^/uploads/"
    assert PhxMediaLibrary.url(media, :thumb) =~ ~r"^/test-uploads/"
    assert PhxMediaLibrary.url(media, :preview, width: 160) =~ ~r"^/test-uploads/.*_160w"

    for {conversion, base} <- [{nil, "/uploads/"}, {:preview, "/test-uploads/"}],
        url <- media |> PhxMediaLibrary.srcset(conversion) |> String.split(", ") do
      assert String.starts_with?(url, base)
    end

    assert PathGenerator.full_path(media, nil)
    assert PathGenerator.full_path(media, :thumb) == nil
  end

  test "a conversion with the original's shape has sizes of its own", %{jpeg: jpeg} do
    # On one disk it shares the original's (ADR-024).
    refute add(jpeg, :responsive_webp).responsive_images["preview"]["reuses"] == nil

    media = add(jpeg)
    refute Map.has_key?(media.responsive_images["preview"], "reuses")
    assert [160, 320, _] = for(v <- Media.responsive_variants(media, :preview), do: v["width"])
  end

  test "upload, then collection, then config, then the media's disk", %{jpeg: jpeg} do
    assert Media.conversions_disk(add(jpeg, :images, disk: :local)) == "local"
    refute Map.has_key?(add(jpeg, :images, disk: :local).custom_properties, "conversions_disk")

    with_env(:conversions_disk, :memory)
    assert Model.conversions_disk(create_test_post(), :images) == :memory
    media = add(jpeg, :images, disk: :local)
    assert Media.conversions_disk(media) == "memory"
    assert_stored(media)

    assert Media.conversions_disk(add(jpeg, :split_disks, conversions_disk: :local)) == "local"
    # The media is on that disk already: nothing to record.
    refute Map.has_key?(add(jpeg, :images, disk: :memory).custom_properties, "conversions_disk")
  end

  test "an unknown disk fails the upload before anything is stored", %{jpeg: jpeg} do
    uploads = fn -> Path.wildcard("priv/static/uploads/**/*.jpg") end
    before = uploads.()

    assert_raise RuntimeError, ~r/Unknown disk: :nowhere/, fn ->
      add(jpeg, :split_disks, conversions_disk: :nowhere)
    end

    assert uploads.() == before
  end

  test "imports, copies and moves", %{jpeg: jpeg} do
    post = create_test_post()

    {:ok, %{inserted: 1}} =
      PhxMediaLibrary.import_media([%{model: post, collection: :split_disks, source: jpeg}])

    imported = PhxMediaLibrary.get_first_media(post, :split_disks)
    on_exit(fn -> Media.delete_files(imported) end)
    assert Media.conversions_disk(imported) == "memory"
    assert_stored(imported)

    # Each takes the target collection's setting, not the source's.
    {:ok, copy} = PhxMediaLibrary.copy_media(imported, post, :images, disk: :local)
    copy = TestRepo.reload!(copy)
    on_exit(fn -> Media.delete_files(copy) end)
    assert Media.conversions_disk(copy) == "local"
    assert_stored(copy)

    old = Media.owned_files(imported)
    {:ok, moved} = PhxMediaLibrary.move_media(imported, post, :images, disk: :local)
    moved = TestRepo.reload!(moved)
    on_exit(fn -> Media.delete_files(moved) end)
    assert Media.conversions_disk(moved) == "local"
    assert_stored(moved)
    for {disk, path} <- old, do: refute(on?(disk, path))
  end

  test "a direct upload", %{jpeg: jpeg} do
    post = create_test_post()
    path = "posts/#{post.id}/#{Ecto.UUID.generate()}/photo.jpg"
    :ok = "local" |> Config.storage_adapter() |> StorageWrapper.put(path, File.read!(jpeg))

    {:ok, media} =
      PhxMediaLibrary.complete_external_upload(post, :split_disks, path, filename: "photo.jpg")

    media = TestRepo.reload!(media)
    on_exit(fn -> Media.delete_files(media) end)
    assert Media.conversions_disk(media) == "memory"
    assert Media.has_conversion?(media, :thumb)
    assert_stored(media)
  end

  test "renaming and deleting reach both disks", %{jpeg: jpeg} do
    media = add(jpeg)
    old = Media.owned_files(media)

    with_env(:file_naming, :slug)
    assert {:ok, renamed} = Pipeline.rename(media)
    assert Media.conversions_disk(renamed) == "memory"
    files = assert_stored(renamed)
    assert length(files) == length(old)
    for {disk, path} <- old -- files, do: refute(on?(disk, path))

    :ok = Media.delete(renamed)
    for {disk, path} <- files, do: refute(on?(disk, path))
  end

  test "the doctor checks both disks, and rebuilds on the right one", %{jpeg: jpeg} do
    media = add(jpeg)
    with_env(:file_naming, :semantic)
    assert Health.check(media) == []

    thumb = PathGenerator.relative_path(media, :thumb)
    :ok = "memory" |> Config.storage_adapter() |> StorageWrapper.delete(thumb)
    assert [{:missing_conversions, ["thumb"]}] = issues = Health.check(media)
    :ok = Health.repair(media, hd(issues))
    assert_stored(TestRepo.reload!(media))

    {:ok, %{failed: 0}} =
      Doctor.repair(
        rebuild: [:webp, :conversions, :responsive, :placeholders],
        collection: "split_disks"
      )

    assert_stored(TestRepo.reload!(media))
  end

  test "clean doesn't take conversions for orphaned files", %{jpeg: jpeg} do
    # Originals in memory, conversions on the local disk, whose files are listed.
    media = add(jpeg, :images, disk: :memory, conversions_disk: :local)
    local = for {"local", path} <- Media.owned_files(media), do: path
    assert local != []

    {:ok, [%{files: {:ok, orphans}}]} = Doctor.clean(disk: "local")
    assert Enum.filter(local, &(&1 in orphans)) == []
    {:ok, [%{records: []}]} = Doctor.clean(disk: "memory")
  end

  test "clean knows files by where they are, whatever the disk is called", %{jpeg: jpeg} do
    disks = Application.fetch_env!(:phx_media_library, :disks)
    root = Path.join(System.tmp_dir!(), "phx_clean_#{System.unique_integer([:positive])}")
    disk = &[adapter: PhxMediaLibrary.Storage.Disk, root: &1, base_url: "/u"]

    with_env(
      :disks,
      disks ++ [outer: disk.(root), inner: disk.(Path.join(root, "public")), cdn: disk.(root)]
    )

    on_exit(fn -> File.rm_rf(root) end)

    media = add(jpeg, :split_disks, disk: :outer, conversions_disk: :inner)
    stray = Path.join(root, "stray.txt")
    File.write!(stray, "no media owns this")

    for disk <- ["outer", "inner", "cdn"] do
      expected = if disk == "inner", do: [], else: ["stray.txt"]
      assert {:ok, [%{files: {:ok, ^expected}}]} = Doctor.clean(disk: disk)
    end

    assert {:ok, _} = Doctor.clean(force: true, records: false)
    refute File.exists?(stray)
    for {disk, path} <- Media.owned_files(media), do: assert(on?(disk, path))
  end

  test "clean knows files through a symlink too", %{jpeg: jpeg} do
    disks = Application.fetch_env!(:phx_media_library, :disks)
    root = Path.join(System.tmp_dir!(), "phx_clean_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    File.ln_s!(root, root <> "_link")
    on_exit(fn -> Enum.each([root, root <> "_link"], &File.rm_rf/1) end)
    disk = &[adapter: PhxMediaLibrary.Storage.Disk, root: &1, base_url: "/u"]
    with_env(:disks, disks ++ [real: disk.(root), linked: disk.(root <> "_link")])

    media = add(jpeg, :split_disks, disk: :real, conversions_disk: :linked)

    for disk <- ["real", "linked"] do
      assert {:ok, [%{files: {:ok, []}}]} = Doctor.clean(disk: disk, force: true, records: false)
    end

    for {disk, path} <- Media.owned_files(media), do: assert(on?(disk, path))
  end

  # Runs `fun` once while clean checks the records, between its two reads of
  # what is there and its deletes.
  defp clean_during(fun) do
    handler = "clean-#{System.unique_integer([:positive])}"
    test = self()

    :telemetry.attach(
      handler,
      [:phx_media_library, :storage, :stop],
      fn _, _, %{operation: operation}, _ ->
        if operation == :exists? and self() == test and Process.put(:cleaned, true) == nil,
          do: Process.put(:during, fun.())
      end,
      nil
    )

    {:ok, _} = Doctor.clean(force: true)
    :telemetry.detach(handler)
    Process.get(:during)
  end

  test "clean leaves what is uploaded or replaced while it runs", %{jpeg: jpeg} do
    # Checked first, as the disk :memory comes before the others here.
    add(jpeg, :images, disk: :memory)
    disks = Application.fetch_env!(:phx_media_library, :disks)
    with_env(:disks, Enum.sort_by(disks, fn {name, _} -> name != :memory end))
    media = add(jpeg, :images, disk: :local)
    original = PathGenerator.relative_path(media, nil)

    uploaded =
      clean_during(fn ->
        :ok = "local" |> Config.storage_adapter() |> StorageWrapper.put(original, "cleaned")
        add(jpeg, :images, disk: :local)
      end)

    for media <- [media, uploaded], {disk, path} <- Media.owned_files(media) do
      assert on?(disk, path)
    end
  end

  # responsive_images["poster"] is also where a video's poster is.
  test "a conversion may be called :poster", %{jpeg: jpeg} do
    media = add(jpeg)

    entry = %{
      "widths" => [160],
      "formats" => ["webp"],
      "width" => 300,
      "height" => 200,
      "path" => "a/poster.jpg"
    }

    media = %{
      media
      | generated_conversions: %{"poster" => "webp"},
        responsive_images: %{"poster" => entry}
    }

    files = Media.owned_files(media)
    assert {"local", "a/poster.jpg"} in files
    assert [{"memory", _}] = Enum.filter(files, fn {_, path} -> path =~ "160w" end)
  end

  test "a disk that is gone from the config leaves all files", %{jpeg: jpeg} do
    media = add(jpeg)
    [_ | _] = files = Media.owned_files(media)
    disks = Application.fetch_env!(:phx_media_library, :disks)
    Application.put_env(:phx_media_library, :disks, Keyword.delete(disks, :memory))
    on_exit(fn -> Application.put_env(:phx_media_library, :disks, disks) end)
    assert_raise RuntimeError, fn -> Media.delete_files(media) end
    Application.put_env(:phx_media_library, :disks, disks)
    for {disk, path} <- files, do: assert(on?(disk, path))
  end

  test "only the library sets the property", %{jpeg: jpeg} do
    media = add(jpeg)

    assert {:error, {:reserved_properties, ["conversions_disk"]}} =
             Media.update_custom_properties(media, %{"conversions_disk" => "local"})

    assert {:error, {:reserved_properties, ["conversions_disk"]}} =
             create_test_post()
             |> PhxMediaLibrary.add(jpeg)
             |> PhxMediaLibrary.with_custom_properties(%{conversions_disk: "local"})
             |> PhxMediaLibrary.to_collection(:images)
  end

  describe "moving stored conversions" do
    test "to the disk now set, without making them again", %{jpeg: jpeg} do
      media = add(jpeg, :split_disks, conversions_disk: :local)
      assert media.responsive_images["preview"]["reuses"] == "original"
      thumb = PathGenerator.relative_path(media, :thumb)
      :ok = "local" |> Config.storage_adapter() |> StorageWrapper.put(thumb, "as it is")
      old = Media.owned_files(media)

      assert {:ok, %{done: 1, failed: 0}} =
               Doctor.repair(rebuild: [:conversions_disk], id: media.id)

      moved = TestRepo.reload!(media)
      assert Media.conversions_disk(moved) == "memory"
      files = assert_stored(moved)
      for {disk, path} <- old -- files, do: refute(on?(disk, path))

      assert {:ok, "as it is"} =
               "memory" |> Config.storage_adapter() |> StorageWrapper.get(thumb)

      # The original's sizes are out of reach now.
      refute Map.has_key?(moved.responsive_images["preview"], "reuses")
      assert length(ResponsiveImages.variants(moved, :preview)) == 3

      assert {:skip, :same_disk} = Pipeline.move_conversions(moved)
    end

    test "back to the media's disk", %{jpeg: jpeg} do
      media = add(jpeg, :images, disk: :local, conversions_disk: :memory)
      assert {:ok, moved} = Pipeline.move_conversions(media)
      refute Map.has_key?(moved.custom_properties, "conversions_disk")
      assert Enum.all?(assert_stored(moved), fn {disk, _} -> disk == "local" end)
    end

    test "between two names of one place, nothing is lost", %{jpeg: jpeg} do
      media = add(jpeg, :images, disk: :local)
      disks = Application.fetch_env!(:phx_media_library, :disks)
      with_env(:disks, Keyword.put(disks, :same, disks[:local]))
      with_env(:conversions_disk, :same)

      assert {:ok, moved} = Pipeline.move_conversions(media)
      assert Media.conversions_disk(moved) == "same"
      for {disk, path} <- Media.owned_files(moved), do: assert(on?(disk, path))

      # Nothing is left of the check that they are.
      directory = media |> PathGenerator.full_path(nil) |> Path.dirname()
      assert length(File.ls!(directory)) == length(Media.owned_files(moved))
    end

    # :a and :alias are one place, :b is another.
    defp hooked_disks(_context) do
      disk = &[adapter: HookedStorage, name: &1, place: &2, base_url: "/x"]
      disks = Application.fetch_env!(:phx_media_library, :disks)

      with_env(
        :disks,
        disks ++ [a: disk.(:a, "a"), alias: disk.(:alias, "a"), b: disk.(:b, "b")]
      )
    end

    defp hook(disk, fun), do: Process.put({:hook, disk}, fun)
    defp unhook(disk), do: Process.delete({:hook, disk})

    defp once(key, fun) do
      unless Process.put({:done, key}, true), do: fun.()
      :cont
    end

    defp put(disk, path, content),
      do: :ok = disk |> Config.storage_adapter() |> StorageWrapper.put(path, content)

    defp get(disk, path), do: disk |> Config.storage_adapter() |> StorageWrapper.get(path)

    defp conversion_paths(media),
      do:
        for(
          {_disk, path} <- Media.owned_files(media),
          path =~ ~r/_(thumb|preview|banner)/,
          do: path
        )

    defp missing(media) do
      for {disk, path} <- Media.owned_files(TestRepo.reload!(media)),
          not on?(disk, path),
          do: path
    end

    # Moved from a to b, with nothing missing and nothing left behind.
    defp assert_moved(media, old) do
      media = TestRepo.reload!(media)
      assert Media.conversions_disk(media) == "b"
      assert missing(media) == []
      for path <- conversion_paths(media) ++ old, do: refute(on?("a", path))
      media
    end

    # Runs `fun` when all of the media's conversions are copied but the last.
    defp at_last_copy(media, disk, fun) do
      last = media |> conversion_paths() |> List.last()
      # The check that the disks differ is a put too.
      hook(disk, fn operation, path ->
        if operation == :put and path == last, do: once(:last_copy, fun), else: :cont
      end)
    end
  end

  describe "moving between disks that" do
    setup :hooked_disks

    setup %{jpeg: jpeg} do
      media = add(jpeg, :images, disk: :a)
      with_env(:conversions_disk, :b)
      %{media: media, paths: conversion_paths(media)}
    end

    test "fail changes nothing, and the next run moves all", %{media: media, paths: paths} do
      second = Enum.at(paths, 1)

      stored_but_failed = fn
        :put, ^second ->
          :ok = Memory.put("b/#{second}", "half", [])
          {:error, :timeout}

        _, _ ->
          :cont
      end

      full = fn operation, _path -> if operation == :put, do: {:error, :enospc}, else: :cont end

      for hook <- [stored_but_failed, full] do
        hook(:b, hook)
        assert {:error, reason} = Pipeline.move_conversions(media)
        assert reason in [:timeout, :enospc]
        assert Media.conversions_disk(TestRepo.reload!(media)) == "a"
        assert missing(media) == []
      end

      unhook(:b)
      assert {:ok, moved} = Pipeline.move_conversions(media)
      assert_moved(moved, paths)
      refute get("b", second) == {:ok, "half"}
    end

    test "can't be read", %{media: media, paths: [first | _] = paths} do
      # One file, and all of them: a bucket that is gone, not files that are.
      timeout = fn _, path -> if path == first, do: {:error, :timeout}, else: :cont end
      gone = fn _, _ -> {:error, {:http_error, 404, %{}}} end

      for {hook, reason} <- [{timeout, :timeout}, {gone, :not_found}] do
        hook(:a, hook)
        assert {:error, ^reason} = Pipeline.move_conversions(media)
        assert Media.conversions_disk(TestRepo.reload!(media)) == "a"
      end

      unhook(:a)
      for path <- paths, do: assert(on?("a", path))
    end

    # S3 answers 403 for a file that isn't there without the right to list.
    test "don't say what is missing", %{media: media, paths: paths} do
      hook(:a, fn :get, path ->
        if path in paths, do: :cont, else: {:error, {:http_error, 403, %{}}}
      end)

      assert {:ok, moved} = Pipeline.move_conversions(media)
      assert_moved(moved, paths)
    end

    test "are one place, with a name that is refused", %{media: media} do
      with_env(:conversions_disk, :alias)
      refused = fn _, _ -> {:error, {:http_error, 403, %{}}} end

      for disk <- [:a, :alias] do
        hook(disk, refused)
        assert {:error, {:http_error, 403, _}} = Pipeline.move_conversions(media)
        unhook(disk)
        assert missing(media) == []
      end

      assert {:ok, moved} = Pipeline.move_conversions(media)
      assert Media.conversions_disk(moved) == "alias"
      assert missing(media) == []
    end

    test "a job wrote to meanwhile", %{media: media, paths: [thumb | _] = paths} do
      late =
        PathGenerator.relative_path(%{media | generated_conversions: %{"late" => "webp"}}, :late)

      at_last_copy(media, :b, fn ->
        put("a", late, "late")
        put("a", thumb, "made again")
        generated = Map.put(media.generated_conversions, "late", "webp")
        {:ok, _} = Media.save_changes(media, generated_conversions: generated)
      end)

      assert {:ok, _} = Pipeline.move_conversions(media)
      assert_moved(media, [late | paths])
      assert get("b", late) == {:ok, "late"}
      assert get("b", thumb) == {:ok, "made again"}
    end

    test "a job that failed again wrote to meanwhile", %{media: media, paths: [thumb | _]} do
      {:ok, media} =
        Media.save_changes(media,
          processing_finished_at: nil,
          processing_failed_at: ~U[2026-01-01 00:00:00Z]
        )

      at_last_copy(media, :b, fn ->
        put("a", thumb, "made again")
        {:ok, _} = Media.save_changes(media, processing_failed_at: ~U[2026-01-02 00:00:00Z])
      end)

      assert {:ok, _} = Pipeline.move_conversions(media)
      assert get("b", thumb) == {:ok, "made again"}
    end

    test "a job still writes to", %{media: media, paths: [thumb | _] = paths} do
      put("a", thumb, "older")

      hook(:a, fn operation, _path ->
        if operation == :put,
          do: once(:move, fn -> {:ok, _} = Pipeline.move_conversions(media) end),
          else: :cont
      end)

      assert :ok = Conversions.process(media, Model.conversions(media, :images))
      assert_moved(media, paths)
      refute get("b", thumb) == {:ok, "older"}
    end

    test "get new file names meanwhile", %{media: media, paths: paths} do
      at_last_copy(media, :b, fn ->
        Application.put_env(:phx_media_library, :file_naming, :slug)
        {:ok, _} = Pipeline.rename(media)
      end)

      on_exit(fn -> Application.delete_env(:phx_media_library, :file_naming) end)
      assert {:ok, moved} = Pipeline.move_conversions(media)
      assert moved.file_name != media.file_name
      assert_moved(moved, paths)
    end

    test "two runs use at once, of which one fails", %{media: media, paths: paths} do
      at_last_copy(media, :b, fn ->
        hook(:b, fn operation, path ->
          if operation == :put and path == List.last(paths), do: {:error, :timeout}, else: :cont
        end)

        assert {:error, :timeout} = Pipeline.move_conversions(media)
        unhook(:b)
      end)

      assert {:ok, moved} = Pipeline.move_conversions(media)
      assert_moved(moved, paths)
    end

    test "the media is deleted from meanwhile", %{media: media, paths: paths} do
      at_last_copy(media, :b, fn -> TestRepo.delete!(media) end)
      assert {:error, :not_found} = Pipeline.move_conversions(media)
      for path <- paths, do: refute(on?("b", path))
    end

    test "are one place, beside work with the media as it was", %{jpeg: jpeg} do
      media = add(jpeg, :responsive_webp, disk: :a, conversions_disk: :a)
      {:ok, media} = Media.save_changes(media, responsive_images: %{})
      with_env(:conversions_disk, :alias)
      assert {:ok, _} = Pipeline.move_conversions(media)
      assert {:ok, _} = Pipeline.responsive(media)
      assert missing(media) == []
    end

    test "a job wrote to, then moved back", %{media: media} do
      {:ok, moved} = Pipeline.move_conversions(media)
      with_env(:conversions_disk, :a)
      {:ok, _} = Pipeline.move_conversions(moved)
      # The job still has the row as it was between the two.
      :ok = Pipeline.delete_left_behind(moved, "a")
      assert missing(media) == []
    end

    # A run reads media in batches, so its records can be minutes old.
    test "another doctor run has read already", %{jpeg: jpeg} do
      second = add(jpeg, :images, disk: :a, conversions_disk: :a)
      with_env(:file_naming, :slug)

      hook(:a, fn operation, _path ->
        if operation == :put,
          do: once(:move, fn -> {:ok, _} = Pipeline.move_conversions(second) end),
          else: :cont
      end)

      assert {:ok, %{done: 2, failed: 0}} =
               Doctor.repair(repairs: [:needs_rename], collection: "images")

      assert Media.conversions_disk(TestRepo.reload!(second)) == "b"
      assert missing(second) == []
    end

    test "no setting tells of stays where it is", %{media: media} do
      for change <- [[collection_name: "gone"], [mediable_type: "gone"]] do
        {:ok, media} = Media.save_changes(media, change)
        assert {:skip, :same_disk} = Pipeline.move_conversions(media)
      end
    end

    test "are the same don't count in a rebuild", %{media: media} do
      with_env(:conversions_disk, :a)

      assert {:ok, %{done: 0, failed: 0}} =
               Doctor.repair(rebuild: [:conversions_disk], id: media.id)
    end
  end
end
