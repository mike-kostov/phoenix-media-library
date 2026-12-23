defmodule PhxMediaLibrary.ConcurrentConnectionsTest do
  # Changes to media from several connections at once, so these tests commit
  # for real instead of running in the sandbox.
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

    media = for _ <- 1..4, do: create_media(mediable_id: post.id, collection_name: "images")
    %{media: media}
  end

  defp at_once(items, fun) do
    items
    |> Enum.map(&Task.async(fn -> Enum.each(1..50, fn n -> fun.(&1, n) end) end))
    |> Task.await_many(60_000)
  end

  test "all writers of one row keep their keys", %{media: [media | _]} do
    at_once(1..4, fn worker, n ->
      {:ok, _} = Media.update_custom_properties(media, %{"key_#{worker}" => n})
    end)

    assert TestRepo.reload!(media).custom_properties == Map.new(1..4, &{"key_#{&1}", 50})
  end

  # On SQLite a transaction that reads first can't always write later.
  test "in a caller's transaction", %{media: media} do
    at_once(media, fn media, n ->
      assert {:ok, _} =
               TestRepo.transaction(fn ->
                 {:ok, _} = Media.update_alt_text(media, "Version #{n}")
               end)
    end)

    for media <- media, do: assert(Media.alt_text(TestRepo.reload!(media)) == "Version 50")
  end

  # Inserting a row that references media locks it for other writes of its key.
  @tag :postgres
  test "beside inserts that reference the media", %{media: [media | _]} do
    TestRepo.query!("CREATE TABLE media_refs (media_id uuid REFERENCES media (id))")
    on_exit(fn -> TestRepo.query!("DROP TABLE media_refs") end)
    test = self()

    writers =
      for n <- 1..2 do
        Task.async(fn ->
          TestRepo.transaction(fn ->
            TestRepo.query!("INSERT INTO media_refs VALUES ($1)", [Ecto.UUID.dump!(media.id)])
            send(test, :inserted)
            receive do: (:go -> :ok)
            {:ok, _} = Media.update_custom_properties(media, %{"key_#{n}" => n})
          end)
        end)
      end

    for _ <- writers, do: assert_receive(:inserted)
    for task <- writers, do: send(task.pid, :go)
    assert [{:ok, _}, {:ok, _}] = Task.await_many(writers)
    assert TestRepo.reload!(media).custom_properties == %{"key_1" => 1, "key_2" => 2}
    TestRepo.query!("DELETE FROM media_refs")
  end
end
