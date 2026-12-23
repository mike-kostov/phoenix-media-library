defmodule PhxMediaLibrary.LostOriginalTest do
  @moduledoc "The doctor reports a file that is gone while smaller copies of it remain."

  use PhxMediaLibrary.DataCase, async: false

  import PhxMediaLibrary.Fixtures

  alias PhxMediaLibrary.{Config, Doctor, Health, Media, PathGenerator, StorageWrapper}

  @moduletag :db

  defp add_photo(collection, disk \\ :local) do
    png = create_temp_image(format: :png, width: 400, height: 300)

    {:ok, media} =
      create_test_post()
      |> PhxMediaLibrary.add(png)
      |> PhxMediaLibrary.to_collection(collection, disk: disk)

    on_exit(fn ->
      File.rm(png)
      Media.delete_files(media)
    end)

    media
  end

  defp delete(media, path),
    do: :ok = media.disk |> Config.storage_adapter() |> StorageWrapper.delete(path)

  test "an original whose smaller sizes remain" do
    media = add_photo(:responsive_plain)
    refute :missing_original in Health.check(media)

    delete(media, PathGenerator.relative_path(media, nil))

    assert Health.check(media) == [:missing_original]
    assert Health.error?(:missing_original)
    assert Health.repair(media, :missing_original) == {:error, :not_repairable}
  end

  test "a WebP kept instead of the original" do
    media = add_photo(:dropped_original)
    refute Enum.any?(Health.check(media), &Health.error?/1)

    delete(media, media.custom_properties["webp"])

    assert :missing_original in Health.check(media)
  end

  test "not when the WebP is still there" do
    media = add_photo(:responsive_webp)
    delete(media, PathGenerator.relative_path(media, nil))

    refute :missing_original in Health.check(media)
  end

  # A disk that answers "no" to exists?/2 because it can't be reached.
  defmodule Unreachable do
    @behaviour PhxMediaLibrary.Storage
    alias PhxMediaLibrary.Storage.Memory

    defdelegate put(path, content, opts), to: Memory
    defdelegate get(path, opts), to: Memory
    defdelegate delete(path, opts), to: Memory
    defdelegate url(path, opts), to: Memory

    def exists?(path, opts), do: path != opts[:unreachable] and Memory.exists?(path, opts)

    def stat(path, _bytes, opts) do
      cond do
        path == opts[:unreachable] -> {:error, {:http_error, 503, ""}}
        Memory.exists?(path, opts) -> {:ok, %{size: 1, header: ""}}
        true -> {:error, :not_found}
      end
    end
  end

  test "not when the storage only failed to answer" do
    media = add_photo(:responsive_plain, :memory)
    original = PathGenerator.relative_path(media, nil)
    disks = Application.fetch_env!(:phx_media_library, :disks)
    on_exit(fn -> Application.put_env(:phx_media_library, :disks, disks) end)

    unreachable = Keyword.merge(disks[:memory], adapter: Unreachable, unreachable: original)
    Application.put_env(:phx_media_library, :disks, Keyword.put(disks, :memory, unreachable))
    refute :missing_original in Health.check(media)

    delete(media, original)
    unreachable = Keyword.put(unreachable, :unreachable, nil)
    Application.put_env(:phx_media_library, :disks, Keyword.put(disks, :memory, unreachable))
    assert :missing_original in Health.check(media)
  end

  test "no files at all is its own issue" do
    media = add_photo(:responsive_plain)
    Media.delete_files(media)

    assert Health.check(media) == [:no_files]
  end

  test "the doctor lists it as an error, and repairs keep the record" do
    media = add_photo(:responsive_plain)
    delete(media, PathGenerator.relative_path(media, nil))
    test = self()
    io = %{info: &send(test, {:line, &1}), yes?: fn _ -> true end}

    assert {:ok, 1} = Doctor.CLI.run(["--id", media.id, "--strict"], io)
    assert lines([]) =~ ~r/original file is gone.*: 1 .*backup/

    assert {:ok, _} = Doctor.CLI.run(["--id", media.id, "--fix", "--regenerate", "--yes"], io)
    assert Config.repo().reload(media)
  end

  defp lines(lines) do
    receive do
      {:line, line} -> lines([line | lines])
    after
      0 -> lines |> Enum.reverse() |> Enum.join("\n")
    end
  end
end
