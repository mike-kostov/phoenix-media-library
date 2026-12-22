defmodule PhxMediaLibrary.TaskInTransactionTest do
  # An upload inside the app's own transaction. The job runs on another
  # connection, which can't see the row until the commit, so these tests
  # commit for real instead of running in the sandbox.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import PhxMediaLibrary.Fixtures

  alias Ecto.Adapters.SQL.Sandbox
  alias PhxMediaLibrary.{AsyncProcessor, Media, TestRepo}

  # Answers as a repo with a full pool, then without the row, then with it.
  defmodule BusyRepo do
    def exists?(_query) do
      looks = Process.get(__MODULE__, 0) + 1
      Process.put(__MODULE__, looks)
      if looks == 1, do: raise(DBConnection.ConnectionError, "request was dropped from queue")
      looks > 2
    end
  end

  @moduletag :db

  setup do
    previous = Application.fetch_env(:phx_media_library, :async_processor)
    Application.put_env(:phx_media_library, :async_processor, AsyncProcessor.Task)
    :ok = Sandbox.mode(TestRepo, :auto)
    post = create_test_post()
    png = create_temp_image(format: :png, width: 400, height: 300)

    on_exit(fn ->
      for media <- Media.for_model(post), do: :ok = Media.permanently_delete(media)
      Sandbox.mode(TestRepo, :manual)
      File.rm(png)

      case previous do
        {:ok, value} -> Application.put_env(:phx_media_library, :async_processor, value)
        :error -> Application.delete_env(:phx_media_library, :async_processor)
      end
    end)

    %{post: post, png: png}
  end

  defp add(post, png) do
    {:ok, media} =
      post |> PhxMediaLibrary.add(png) |> PhxMediaLibrary.to_collection(:images, disk: :local)

    media
  end

  defp monitor_job do
    [job] = Task.Supervisor.children(PhxMediaLibrary.TaskSupervisor)
    Process.monitor(job)
  end

  test "the job waits for the commit, then makes the conversions", %{post: post, png: png} do
    {:ok, {media, ref}} =
      TestRepo.transaction(fn ->
        media = add(post, png)
        ref = monitor_job()
        # Long enough for a job that doesn't wait to look for the row and stop.
        refute_receive {:DOWN, ^ref, :process, _pid, _reason}, 500
        {media, ref}
      end)

    assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 10_000

    media = TestRepo.reload!(media)
    assert Media.processing_status(media) == :done
    assert Media.has_conversion?(media, :thumb)
  end

  test "a move waits for its own commit, not for the row it replaces", %{post: post, png: png} do
    media = add(post, png)
    ref = monitor_job()
    assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 10_000

    {:ok, {moved, ref}} =
      TestRepo.transaction(fn ->
        {:ok, moved} =
          PhxMediaLibrary.move_media(TestRepo.reload!(media), post, :avatar, disk: :local)

        ref = monitor_job()
        refute_receive {:DOWN, ^ref, :process, _pid, _reason}, 500
        {moved, ref}
      end)

    assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 10_000
    assert Media.processing_status(TestRepo.reload!(moved)) == :done
  end

  test "after a rollback the job gives up, and says so", %{post: post, png: png} do
    {:error, {media, job}} =
      TestRepo.transaction(fn ->
        media = add(post, png)
        [job] = Task.Supervisor.children(PhxMediaLibrary.TaskSupervisor)
        TestRepo.rollback({media, job})
      end)

    # The real job would wait a minute; its wait is run here, shorter.
    Task.Supervisor.terminate_child(PhxMediaLibrary.TaskSupervisor, job)

    log = capture_log(fn -> refute AsyncProcessor.Task.await_commit(media, 200) end)
    assert log =~ media.id
    assert log =~ "rolled back"
  end

  test "a busy pool doesn't end the wait" do
    media = %Media{id: Ecto.UUID.generate(), uuid: Ecto.UUID.generate()}
    Application.put_env(:phx_media_library, :repo, BusyRepo)
    on_exit(fn -> Application.put_env(:phx_media_library, :repo, TestRepo) end)

    assert capture_log(fn -> assert AsyncProcessor.Task.await_commit(media) end) == ""

    # Nor does it extend it, and the warning says why.
    Process.delete(BusyRepo)
    log = capture_log(fn -> refute AsyncProcessor.Task.await_commit(media, 0) end)
    assert log =~ "dropped from queue"
  end

  test "a repo that no longer answers ends the wait, without a crash" do
    media = %Media{id: Ecto.UUID.generate(), uuid: Ecto.UUID.generate()}

    # As in an app's test that has ended: no connection for this process.
    Sandbox.mode(TestRepo, :manual)
    log = capture_log(fn -> refute AsyncProcessor.Task.await_commit(media) end)
    Sandbox.mode(TestRepo, :auto)

    assert log =~ media.id
  end
end
