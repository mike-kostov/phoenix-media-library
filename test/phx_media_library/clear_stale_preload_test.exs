defmodule PhxMediaLibrary.ClearStalePreloadTest do
  # clear_collection/2 and clear_media/1 delete every row, so they must
  # delete every row's files, whatever the caller's struct has preloaded.
  use PhxMediaLibrary.DataCase, async: false

  import PhxMediaLibrary.Fixtures

  alias PhxMediaLibrary.{Config, Media, StorageWrapper}

  @moduletag :db

  setup do
    txt = create_temp_file("notes", "notes.txt")
    on_exit(fn -> File.rm(txt) end)
    %{txt: txt, post: TestRepo.insert!(%PhxMediaLibrary.TestPost{title: "Post"})}
  end

  defp add(post, txt) do
    {:ok, media} =
      post |> PhxMediaLibrary.add(txt) |> PhxMediaLibrary.to_collection(:images, disk: :memory)

    media
  end

  defp stored?(media) do
    :memory
    |> Config.storage_adapter()
    |> StorageWrapper.exists?(media |> Media.owned_paths() |> hd())
  end

  for {name, clear} <- [
        clear_collection: quote(do: &PhxMediaLibrary.clear_collection(&1, :images)),
        clear_media: quote(do: &PhxMediaLibrary.clear_media/1)
      ] do
    test "#{name} deletes files added after the preload", %{post: post, txt: txt} do
      early = add(post, txt)
      post = TestRepo.preload(post, [:media, :images])
      late = add(post, txt)

      assert {:ok, 2} = unquote(clear).(post)

      assert TestRepo.all(Media) == []
      refute stored?(early)
      refute stored?(late)
    end

    test "#{name} deletes files a filtered preload left out", %{post: post, txt: txt} do
      media = for _ <- 1..3, do: add(post, txt)
      first = from(m in Media, where: m.id == ^hd(media).id)
      post = TestRepo.preload(post, media: first, images: first)

      assert {:ok, 3} = unquote(clear).(post)
      refute Enum.any?(media, &stored?/1)
    end

    test "#{name} leaves a media moved away or added meanwhile", %{post: post, txt: txt} do
      media = add(post, txt)
      other = TestRepo.insert!(%PhxMediaLibrary.TestPost{title: "Other"})
      test_pid = self()

      # The :start event comes after the rows are read, before any is deleted.
      :telemetry.attach(
        {__MODULE__, test_pid},
        [:phx_media_library, :batch, :start],
        fn _event, _measurements, _metadata, _config ->
          {:ok, moved} = PhxMediaLibrary.move_media(media, other, :images)
          send(test_pid, {:meanwhile, moved, add(post, txt)})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach({__MODULE__, test_pid}) end)

      assert {:ok, 0} = unquote(clear).(post)
      assert_received {:meanwhile, moved, added}

      for media <- [moved, added] do
        assert TestRepo.reload(media)
        assert stored?(media)
      end
    end
  end

  test "more rows than one statement deletes", %{post: post} do
    now = DateTime.utc_now(:second)

    rows =
      for n <- 1..1_100 do
        %{
          id: PhxMediaLibrary.UUIDv7.generate(),
          uuid: Ecto.UUID.generate(),
          collection_name: "images",
          name: "row",
          file_name: "row.txt",
          mime_type: "text/plain",
          disk: "memory",
          size: 1,
          mediable_type: "posts",
          mediable_id: post.id,
          order_column: n,
          inserted_at: now,
          updated_at: now
        }
      end

    TestRepo.insert_all(Media, rows)
    assert {:ok, 1_100} = PhxMediaLibrary.clear_collection(post, :images)
    assert TestRepo.all(Media) == []
  end
end
