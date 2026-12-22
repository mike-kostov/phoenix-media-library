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

  test "each succeeds, and the last one's order is stored", %{post: post, ids: ids} do
    for _round <- 1..5 do
      orders = for _ <- 1..4, do: Enum.shuffle(ids)

      results =
        orders
        |> Enum.map(&Task.async(fn -> PhxMediaLibrary.reorder(post, :images, &1) end))
        |> Task.await_many(30_000)

      assert results == List.duplicate({:ok, 6}, 4)

      media = PhxMediaLibrary.get_media(post, :images)
      assert Enum.map(media, & &1.order_column) == Enum.to_list(1..6)
      assert Enum.map(media, & &1.id) in orders
    end
  end
end
