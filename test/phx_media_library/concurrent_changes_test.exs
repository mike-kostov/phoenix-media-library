defmodule PhxMediaLibrary.ConcurrentChangesTest do
  # A row's maps have several writers: background jobs, repairs, alt text. Each
  # changes its own keys, whatever the copy of the row it read before.
  use PhxMediaLibrary.DataCase, async: false

  import PhxMediaLibrary.Fixtures

  alias PhxMediaLibrary.{Media, Model, Pipeline}

  @moduletag :db

  setup do
    png = create_temp_image(format: :png, width: 200, height: 100)
    on_exit(fn -> File.rm(png) end)

    {:ok, media} =
      create_test_post() |> PhxMediaLibrary.add(png) |> PhxMediaLibrary.to_collection(:images)

    %{media: TestRepo.reload!(media)}
  end

  test "an edit from an old copy keeps what was written since", %{media: old} do
    {:ok, _} = Media.save_changes(old, custom_properties: %{"webp" => "a.webp"})
    {:ok, media} = Media.update_alt_text(old, "A dress")

    assert media.custom_properties == %{"alt" => "A dress", "webp" => "a.webp"}
    assert TestRepo.reload!(old).custom_properties == media.custom_properties
  end

  test "an edit wins over a newer value of its own key", %{media: media} do
    {:ok, old} = Media.update_alt_text(media, "A dress")
    {:ok, _} = Media.update_alt_text(old, "A shirt")
    {:ok, media} = Media.update_alt_text(old, "A dress")
    assert media.custom_properties["alt"] == "A dress"
  end

  test "a step from an old copy changes and removes only its own keys", %{media: media} do
    {:ok, old} = Media.save_changes(media, custom_properties: %{"webp" => "a.webp"})
    {:ok, _} = Media.update_alt_text(old, "A dress")
    {:ok, _} = Media.save_changes(old, custom_properties: %{"avif" => "a.avif"})

    assert TestRepo.reload!(old).custom_properties == %{"alt" => "A dress", "avif" => "a.avif"}
  end

  test "two jobs that overlap keep each other's conversions and placeholders", %{media: media} do
    {:ok, media} = Media.save_changes(media, generated_conversions: %{}, responsive_images: %{})
    [thumb, preview | _] = Model.conversions(media, :images)
    test = self()

    # The first job is stopped after it read the row, until the second is done.
    :telemetry.attach(
      "overlap",
      [:phx_media_library, :conversion, :start],
      fn _event, _measurements, %{conversion: name}, _ ->
        if name == thumb.name do
          :telemetry.detach("overlap")
          send(test, {:second, Pipeline.conversions(media, only: [preview.name])})
        end
      end,
      nil
    )

    assert :ok = Pipeline.conversions(media, only: [thumb.name])
    assert_received {:second, :ok}

    media = TestRepo.reload!(media)
    assert Map.keys(media.generated_conversions) |> Enum.sort() == ["preview", "thumb"]
    assert Map.has_key?(media.responsive_images, "original")
  end

  test "variants and a placeholder of the same image keep each other", %{media: media} do
    {:ok, old} = Media.save_changes(media, responsive_images: %{"blurhash" => "x"})
    sizes = %{"widths" => [160], "formats" => ["webp"]}
    put = &Media.save_changes(old, responsive_images: Map.put(old.responsive_images, "thumb", &1))

    {:ok, _} = put.(sizes)
    {:ok, media} = put.(%{"placeholder" => %{"color" => "#fff"}})

    assert media.responsive_images["thumb"] ==
             Map.put(sizes, "placeholder", %{"color" => "#fff"})
  end

  test "atom keys, as in media just added, are the row's string keys", %{media: media} do
    media = %{media | custom_properties: %{credit: "Ann", alt: "A dress"}}
    {:ok, _} = Media.update_custom_properties(media, %{credit: "Ann", alt: "A dress"})
    {:ok, media} = Media.save_changes(media, custom_properties: %{credit: "Bob"})
    assert media.custom_properties == %{"credit" => "Bob"}
    assert TestRepo.reload!(media).custom_properties == %{"credit" => "Bob"}
  end

  test "a deleted row leaves the caller's transaction alone", %{media: media} do
    TestRepo.delete!(media)

    assert {:ok, :rescued} =
             TestRepo.transaction(fn ->
               assert_raise Ecto.StaleEntryError, fn -> Media.update_alt_text(media, "Gone") end
               :rescued
             end)
  end

  test "a deleted row is still an error", %{media: media} do
    TestRepo.delete!(media)

    assert_raise Ecto.StaleEntryError, fn ->
      Media.save_changes(media, custom_properties: %{"webp" => "a.webp"})
    end
  end
end
