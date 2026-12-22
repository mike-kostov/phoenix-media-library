defmodule PhxMediaLibrary.Storage.DeleteManyTest do
  # delete_many/2 is optional: adapters without it get one delete per file.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias PhxMediaLibrary.{Media, StorageWrapper}

  defmodule Single do
    def delete(path, opts) do
      send(opts[:pid], {:delete, path})
      if path =~ "b", do: {:error, :denied}, else: :ok
    end
  end

  defmodule Bulk do
    def delete_many(paths, opts) do
      send(opts[:pid], {:delete_many, paths})
      :ok
    end
  end

  test "without the callback every file is tried, and what failed is returned and logged" do
    storage = %StorageWrapper{adapter: Single, config: [pid: self()]}

    log =
      capture_log(fn ->
        assert {:error, [{"b", :denied}]} = StorageWrapper.delete_many(storage, ["a", "b", "c"])
      end)

    assert log =~ "b (:denied)"
    for path <- ["a", "b", "c"], do: assert_received({:delete, ^path})
    assert :ok = StorageWrapper.delete_many(storage, [])
  end

  test "a media item's file that can't be deleted is logged by its path" do
    disks = Application.fetch_env!(:phx_media_library, :disks)
    on_exit(fn -> Application.put_env(:phx_media_library, :disks, disks) end)
    disk = [adapter: Single, pid: self()]
    Application.put_env(:phx_media_library, :disks, [{:failing, disk} | disks])

    media = %Media{
      id: "media-id",
      uuid: "uuid",
      disk: "failing",
      file_name: "b.txt",
      mediable_type: "posts",
      mediable_id: "1"
    }

    log = capture_log(fn -> assert :ok = Media.delete_files(media) end)
    assert_received {:delete, path}
    assert log =~ "#{path} (:denied)"
  end

  test "with it there is one call and one event, which has a path like the others" do
    test_pid = self()

    :telemetry.attach(
      {__MODULE__, test_pid},
      [:phx_media_library, :storage, :stop],
      fn _event, _measurements, metadata, _config ->
        if metadata.adapter == Bulk, do: send(test_pid, {:event, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach({__MODULE__, test_pid}) end)
    storage = %StorageWrapper{adapter: Bulk, config: [pid: self()]}

    assert :ok = StorageWrapper.delete_many(storage, ["a", "b"])
    assert_received {:delete_many, ["a", "b"]}
    assert_received {:event, %{operation: :delete_many, path: "a", paths: ["a", "b"]}}
    refute_received {:event, _}
  end
end
