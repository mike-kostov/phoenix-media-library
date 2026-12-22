defmodule PhxMediaLibrary.ImageProcessorTest do
  # Not async: the atom table is global.
  use ExUnit.Case, async: false

  alias PhxMediaLibrary.ImageProcessor.Image, as: Processor
  alias Vix.Vips.Operation

  setup do
    dir =
      Path.join(System.tmp_dir!(), "phx_media_processor_#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, image} = Image.new(4, 4, color: :red)
    %{dir: dir, image: image}
  end

  test "saving under unknown extensions creates no atoms", %{dir: dir, image: image} do
    save = fn ->
      Processor.save(image, Path.join(dir, "x.zz#{System.unique_integer([:positive])}"))
    end

    # The first call loads code, which creates atoms of its own.
    save.()
    before = :erlang.system_info(:atom_count)
    for _ <- 1..100, do: save.()

    # The bug created one atom per extension (+100).
    assert :erlang.system_info(:atom_count) - before < 5
  end

  test "known formats still save as that format", %{dir: dir, image: image} do
    for {ext, mime} <- [
          {"jpg", "image/jpeg"},
          {"JPEG", "image/jpeg"},
          {"png", "image/png"},
          {"webp", "image/webp"},
          {"gif", "image/gif"},
          {"tiff", "image/tiff"}
        ] do
      path = Path.join(dir, "out.#{ext}")
      assert {:ok, _} = Processor.save(image, path), ext

      header = path |> File.read!() |> binary_part(0, 32)
      assert PhxMediaLibrary.MimeDetector.detect(header, path) == {:ok, mime}, ext
    end
  end

  test "a placeholder of a wide-gamut photo is in sRGB, without its color profile", %{dir: dir} do
    # Phones save photos in Display P3. The profile alone is about 500 bytes.
    {:ok, red} = Image.new(400, 300, color: [230, 60, 40])
    {:ok, red} = Operation.copy(red, interpretation: :VIPS_INTERPRETATION_sRGB)
    path = Path.join(dir, "p3.jpg")
    :ok = Operation.jpegsave(red, path, profile: "p3")
    {:ok, photo} = Processor.open(path)

    assert {:ok, %{data_uri: "data:image/webp;base64," <> data}} =
             Processor.tiny_placeholder(photo, 32)

    {:ok, tiny} = data |> Base.decode64!() |> Image.from_binary()
    {:ok, fields} = Vix.Vips.Image.header_field_names(tiny)
    refute "icc-profile-data" in fields

    # The same red is [251, 31, 16] in sRGB. Without the conversion it's duller.
    {:ok, [r, g, b]} = Image.average(tiny)
    assert_in_delta r, 251, 5
    assert_in_delta g, 31, 5
    assert_in_delta b, 16, 5
  end
end
