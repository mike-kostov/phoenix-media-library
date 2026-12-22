defmodule PhxMediaLibrary.UndeclaredCollectionTest do
  # ADR-028: a file goes only to a collection the model declares.
  use PhxMediaLibrary.DataCase, async: false

  import ExUnit.CaptureIO
  import PhxMediaLibrary.Fixtures

  alias PhxMediaLibrary.{
    Config,
    Conversions,
    LiveUpload,
    Media,
    MediaLive,
    Model,
    StorageWrapper
  }

  # A schema that doesn't use HasMedia can't declare collections.
  defmodule Plain do
    use Ecto.Schema

    @primary_key {:id, :binary_id, autogenerate: true}
    schema "plain" do
    end
  end

  @moduletag :db

  setup do
    txt = create_temp_file("notes", "notes.txt")
    on_exit(fn -> File.rm(txt) end)
    %{txt: txt, post: create_test_post(), memory: Config.storage_adapter(:memory)}
  end

  defp add(model, source, name),
    do: model |> PhxMediaLibrary.add(source) |> PhxMediaLibrary.to_collection(name, disk: :memory)

  describe "a file for an undeclared collection" do
    test "raises, naming the model and what it declares", %{txt: txt, post: post} do
      error = assert_raise ArgumentError, fn -> add(post, txt, :imags) end

      assert error.message =~ "PhxMediaLibrary.TestPost doesn't declare"
      assert error.message =~ ":imags"
      assert error.message =~ ":images, :documents"
      assert PhxMediaLibrary.get_media(post) == []
    end

    test "raises before the source is read", %{post: post} do
      stream = Stream.map(["a"], fn _ -> flunk("the source was read") end)
      assert_raise ArgumentError, fn -> add(post, {:stream, stream, "a.txt"}, :imags) end
    end

    test "raises for a model that can't declare any", %{txt: txt} do
      error = assert_raise ArgumentError, fn -> add(%Plain{id: "1"}, txt, :images) end
      assert error.message =~ "It declares none"
      assert error.message =~ "use PhxMediaLibrary.HasMedia"
    end

    test "raises before a direct upload starts", %{post: post} do
      assert_raise ArgumentError, ~r/:imags/, fn ->
        PhxMediaLibrary.presigned_upload(post, :imags, filename: "a.jpg", disk: :memory)
      end
    end

    test "keeps an object already uploaded directly", %{post: post, memory: memory} do
      key = "posts/#{post.id}/#{Ecto.UUID.generate()}/a.txt"
      :ok = StorageWrapper.put(memory, key, "notes")

      assert_raise ArgumentError, ~r/:imags/, fn ->
        PhxMediaLibrary.complete_external_upload(post, :imags, key,
          filename: "a.txt",
          disk: :memory
        )
      end

      assert StorageWrapper.exists?(memory, key)
    end

    test "fails its import entry; the others go on", %{txt: txt, post: post} do
      wrong = %{model: post, collection: :imags, source: txt, disk: :memory}
      right = %{wrong | collection: :documents}

      assert {:ok, %{inserted: 1, failed: [{^wrong, {:exception, message}}]}} =
               PhxMediaLibrary.import_media([wrong, right])

      assert message =~ ":imags"
    end

    test "leaves a moved media item where it was", %{txt: txt, post: post} do
      {:ok, media} = add(post, txt, :documents)

      assert_raise ArgumentError, ~r/:imags/, fn ->
        PhxMediaLibrary.move_media(media, post, :imags)
      end

      assert TestRepo.reload!(media).collection_name == "documents"
      assert PhxMediaLibrary.get_media(post) |> length() == 1
    end

    test "raises before a copied or moved file is fetched", %{txt: txt, post: post} do
      {:ok, media} = add(post, txt, :documents)
      :ok = Media.delete_files(media)

      for transfer <- [&PhxMediaLibrary.copy_media/3, &PhxMediaLibrary.move_media/3] do
        assert_raise ArgumentError, ~r/:imags/, fn -> transfer.(media, post, :imags) end
      end
    end

    test "raises when its upload form opens", %{post: post} do
      assert_raise ArgumentError, ~r/:imags/, fn ->
        LiveUpload.allow_media_upload(%Phoenix.LiveView.Socket{}, :photos,
          model: post,
          collection: :imags
        )
      end

      assert_raise ArgumentError, ~r/:imags/, fn ->
        MediaLive.update(
          %{id: "media", model: post, collection: :imags},
          %Phoenix.LiveView.Socket{}
        )
      end
    end
  end

  # In development, modules are loaded when first used.
  test "a model that isn't loaded yet has its collections" do
    note = %PhxMediaLibrary.TestNote{}
    :code.purge(PhxMediaLibrary.TestNote)
    :code.delete(PhxMediaLibrary.TestNote)

    assert %{name: :photos} = PhxMediaLibrary.Model.collection!(note, :photos)
  end

  test "media stored before its collection was removed can be used", %{
    txt: txt,
    post: post,
    memory: memory
  } do
    {:ok, media} = add(post, txt, :documents)
    media = media |> Ecto.Changeset.change(collection_name: "removed") |> TestRepo.update!()
    [path] = Media.owned_paths(media)

    assert [%Media{}] = PhxMediaLibrary.get_media(post, :removed)
    assert PhxMediaLibrary.url(media) =~ media.file_name
    assert {:ok, _} = PhxMediaLibrary.move_media(media, post, :documents, disk: :memory)
    refute StorageWrapper.exists?(memory, path)
  end

  test "media of a removed collection keeps its background job and can be deleted", %{
    post: post,
    memory: memory
  } do
    png = create_temp_image(format: :png, width: 400, height: 300)
    {:ok, media} = add(post, png, :images)
    File.rm!(png)
    media = media |> Ecto.Changeset.change(collection_name: "removed") |> TestRepo.update!()

    assert :ok = Conversions.process(media, Model.conversions(media, "removed"))
    media = TestRepo.reload!(media)
    paths = Media.owned_paths(media)
    assert Enum.all?(paths, &StorageWrapper.exists?(memory, &1))

    assert {:ok, 1} = PhxMediaLibrary.clear_collection(post, :removed)
    refute Enum.any?(paths, &StorageWrapper.exists?(memory, &1))
  end

  describe "compiling a model" do
    defp warnings(body) do
      name = "PhxMediaLibrary.Compiled#{System.unique_integer([:positive])}"

      capture_io(:stderr, fn ->
        [{module, _}] =
          Code.compile_string("""
          defmodule #{name} do
            use Ecto.Schema
            use PhxMediaLibrary.HasMedia
            #{body}
          end
          """)

        :code.purge(module)
        :code.delete(module)
      end)
    end

    test "warns when it declares no collections" do
      assert warnings(~s|schema "a" do has_media() end|) =~ "declares no media collections"
    end

    test "warns about has_media/1 with an undeclared name, in both styles" do
      for collections <- [
            "media_collections do collection :avatar end",
            "def media_collections, do: [collection(:avatar)]"
          ] do
        output = warnings(~s|schema "a" do has_media(:avatr) end\n| <> collections)
        assert output =~ "has_media(:avatr)"
        assert output =~ "nofile:1"
      end
    end

    test "warns about a conversion for an undeclared collection" do
      assert warnings("""
             schema "a" do has_media() end
             media_collections do collection :images end
             media_conversions do convert :thumb, width: 10, collections: [:images, :imags] end
             """) =~ "the conversion :thumb to :imags"
    end

    test "is silent when the names match" do
      assert warnings("""
             schema "a" do
               has_media()
               has_media(:images)
             end
             media_collections do collection :images end
             media_conversions do convert :thumb, width: 10, collections: [:images] end
             """) == ""
    end

    test "warns beside a hand-written association with another condition" do
      assert warnings("""
             schema "a" do
               has_many :shown, PhxMediaLibrary.Media,
                 foreign_key: :mediable_id,
                 where: [collection_name: {:in, ["images", "docs"]}]
               has_media(:imags)
             end
             media_collections do collection :images end
             """) =~ "has_media(:imags)"
    end

    test "is silent when collections need the running app" do
      for body <- [
            "Application.fetch_env!(:no_such_app, :collections)",
            "Agent.get(:no_such_agent, & &1)"
          ] do
        assert warnings("""
               schema "a" do has_media() end
               def media_collections, do: #{body}
               """) == ""
      end
    end
  end
end
