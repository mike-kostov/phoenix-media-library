defmodule PhxMediaLibrary.ReorderTest do
  # reorder/3 with a partial list: the unlisted items go after the listed ones.
  use PhxMediaLibrary.DataCase, async: false

  import PhxMediaLibrary.Fixtures

  alias PhxMediaLibrary.Media

  @moduletag :db

  setup do
    post = create_test_post()

    ids =
      for n <- 1..4,
          do: create_media(mediable_id: post.id, order_column: n, collection_name: "images").id

    %{post: post, ids: ids}
  end

  defp order(post), do: for(m <- PhxMediaLibrary.get_media(post, :images), do: m.id)
  defp positions(post), do: for(m <- PhxMediaLibrary.get_media(post, :images), do: m.order_column)

  test "unlisted items keep their order, after the listed ones", %{post: post, ids: [a, b, c, d]} do
    assert {:ok, 1} = PhxMediaLibrary.reorder(post, :images, [c])
    assert order(post) == [c, a, b, d]

    assert {:ok, 2} = PhxMediaLibrary.reorder(post, :images, [d, b])
    assert order(post) == [d, b, c, a]
    assert positions(post) == [1, 2, 3, 4]
  end

  test "IDs from elsewhere, repeated or invalid take no position", %{
    post: post,
    ids: [a, b, c, d]
  } do
    other =
      create_media(mediable_id: create_test_post().id, order_column: 7, collection_name: "images")

    assert {:ok, 2} =
             PhxMediaLibrary.reorder(post, :images, [
               other.id,
               d,
               d,
               "not-an-id",
               String.upcase(a)
             ])

    assert order(post) == [d, a, b, c]
    assert positions(post) == [1, 2, 3, 4]
    assert TestRepo.reload!(other).order_column == 7
  end

  test "an empty list keeps the order", %{post: post, ids: ids} do
    assert {:ok, 0} = PhxMediaLibrary.reorder(post, :images, [])
    assert order(post) == ids
  end

  test "other collections of the record are untouched", %{post: post, ids: [a, b | _]} do
    doc = create_media(mediable_id: post.id, order_column: 9, collection_name: "documents")
    assert {:ok, 2} = PhxMediaLibrary.reorder(post, :images, [b, a])
    assert TestRepo.get!(Media, doc.id).order_column == 9
  end
end
