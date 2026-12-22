defmodule PhxMediaLibrary.ReorderConcurrencyTest do
  # Reorders from several connections at once, so these tests commit for real
  # instead of running in the sandbox.
  use ExUnit.Case, async: false

  import PhxMediaLibrary.Fixtures

  alias Ecto.Adapters.SQL.Sandbox
  alias PhxMediaLibrary.{Media, TestRepo}

  @moduletag :db

  setup do
    :ok = Sandbox.mode(TestRepo, :auto)
    post = create_test_post()

    on_exit(fn ->
      for media <- Media.for_model(post), do: TestRepo.delete!(media)
      Sandbox.mode(TestRepo, :manual)
    end)

    ids =
      for n <- 1..6,
          do: create_media(mediable_id: post.id, order_column: n, collection_name: "images").id

    %{post: post, ids: ids}
  end

  # Each worker keeps reordering, so they overlap at every point: a single
  # round of simultaneous reorders seldom shows a deadlock.
  test "each succeeds, and one of the last orders is stored", %{post: post, ids: ids} do
    last_orders =
      1..4
      |> Enum.map(fn _worker ->
        Task.async(fn ->
          for _ <- 1..100, reduce: nil do
            _previous ->
              order = Enum.shuffle(ids)
              assert {:ok, 6} = PhxMediaLibrary.reorder(post, :images, order)
              order
          end
        end)
      end)
      |> Task.await_many(60_000)

    media = PhxMediaLibrary.get_media(post, :images)
    assert Enum.map(media, & &1.order_column) == Enum.to_list(1..6)
    assert Enum.map(media, & &1.id) in last_orders
  end

  # On SQLite the lock keeps other writes out altogether.
  @tag :postgres
  test "media added once the rows are locked keeps its position", %{post: post, ids: ids} do
    test_pid = self()

    :telemetry.attach(
      {__MODULE__, test_pid},
      TestRepo.config()[:telemetry_prefix] ++ [:query],
      fn _event, _measurements, metadata, _config ->
        if self() == test_pid and metadata.query =~ "FOR UPDATE" do
          attrs = [mediable_id: post.id, order_column: 99, collection_name: "images"]
          Task.await(Task.async(fn -> create_media(attrs) end))
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach({__MODULE__, test_pid}) end)
    reversed = Enum.reverse(ids)
    assert {:ok, 6} = PhxMediaLibrary.reorder(post, :images, reversed)

    media = PhxMediaLibrary.get_media(post, :images)
    assert Enum.map(media, & &1.order_column) == Enum.to_list(1..6) ++ [99]
    assert Enum.map(Enum.take(media, 6), & &1.id) == reversed
  end
end
