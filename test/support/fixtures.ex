defmodule PhxMediaLibrary.Fixtures do
  @moduledoc """
  Test fixtures for PhxMediaLibrary tests.
  """

  alias PhxMediaLibrary.{Media, TestRepo}
  alias Vix.Vips.Image, as: VipsImage
  alias Vix.Vips.{MutableImage, Operation}

  @fixtures_path Path.expand("fixtures", __DIR__)

  @doc """
  Returns the path to a test fixture file.
  """
  def fixture_path(filename) do
    Path.join(@fixtures_path, filename)
  end

  @doc """
  Creates a temporary file with the given content.
  Returns the path to the temporary file.
  """
  def create_temp_file(content, filename \\ "test_file.txt") do
    dir = System.tmp_dir!()
    path = Path.join(dir, "phx_media_test_#{:erlang.unique_integer([:positive])}_#{filename}")
    File.write!(path, content)
    path
  end

  @doc """
  Creates a one-page PDF (a red rectangle on a 600x400 page) and returns
  its path.
  """
  def create_temp_pdf(filename \\ "report.pdf") do
    content = "1 0 0 rg 50 50 500 300 re f"

    objects = [
      "<< /Type /Catalog /Pages 2 0 R >>",
      "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
      "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 400] /Contents 4 0 R >>",
      "<< /Length #{byte_size(content)} >>\nstream\n#{content}\nendstream"
    ]

    header = "%PDF-1.4\n"

    {body, offsets} =
      objects
      |> Enum.with_index(1)
      |> Enum.reduce({header, []}, fn {object, n}, {acc, offsets} ->
        {acc <> "#{n} 0 obj\n#{object}\nendobj\n", [byte_size(acc) | offsets]}
      end)

    xref =
      "xref\n0 #{length(objects) + 1}\n0000000000 65535 f \n" <>
        Enum.map_join(
          Enum.reverse(offsets),
          "",
          &(String.pad_leading("#{&1}", 10, "0") <> " 00000 n \n")
        )

    trailer =
      "trailer\n<< /Size #{length(objects) + 1} /Root 1 0 R >>\nstartxref\n#{byte_size(body)}\n%%EOF\n"

    create_temp_file(body <> xref <> trailer, filename)
  end

  @doc """
  Creates a temporary image file.
  Returns the path to the temporary file.
  """
  def create_temp_image(opts \\ []) do
    width = Keyword.get(opts, :width, 100)
    height = Keyword.get(opts, :height, 100)
    color = Keyword.get(opts, :color, "red")
    format = Keyword.get(opts, :format, :png)

    filename = "test_image_#{:erlang.unique_integer([:positive])}.#{format}"
    path = Path.join(System.tmp_dir!(), filename)

    # Create a simple colored image using Image library
    case Image.new(width, height, color: color) do
      {:ok, image} ->
        Image.write!(image, path)
        path

      {:error, _reason} ->
        # Fallback: create a minimal valid PNG
        create_minimal_png(path)
        path
    end
  end

  @doc """
  Creates a noisy, photo-like JPEG with an embedded sRGB color profile, like
  a camera upload: placeholders made from it must not carry the profile.
  """
  def create_photo_with_profile(width \\ 400, height \\ 300) do
    path = Path.join(System.tmp_dir!(), "photo_#{:erlang.unique_integer([:positive])}.jpg")
    {:ok, noise} = Operation.gaussnoise(width, height, mean: 128.0, sigma: 40.0)
    {:ok, rgb} = Operation.bandjoin([noise, noise, noise])
    {:ok, rgb} = Operation.cast(rgb, :VIPS_FORMAT_UCHAR)
    {:ok, rgb} = Operation.copy(rgb, interpretation: :VIPS_INTERPRETATION_sRGB)
    :ok = Operation.jpegsave(rgb, path, profile: "srgb")
    path
  end

  @doc """
  Creates a photo as a phone stores a portrait one: 800x600 pixels lying on
  their side, with an EXIF orientation that turns them upright, so it is
  shown as 600x800. Red, with a blue square in the top right corner as
  shown. It carries a GPS position, a camera name, XMP and, in a JPEG, IPTC.

  Options: `:format` (default `:jpg`), `:orientation` (default 6).
  """
  def create_phone_photo(opts \\ []) do
    name = "phone_#{:erlang.unique_integer([:positive])}.#{Keyword.get(opts, :format, :jpg)}"
    path = Path.join(System.tmp_dir!(), name)

    red = Image.new!(800, 600, color: [255, 0, 0])
    blue = Image.new!(200, 200, color: [0, 0, 255])
    {:ok, photo} = Operation.insert(red, blue, 0, 0)

    {:ok, photo} =
      VipsImage.mutate(photo, fn mut ->
        :ok = MutableImage.set(mut, "orientation", :gint, Keyword.get(opts, :orientation, 6))
        :ok = MutableImage.set(mut, "exif-ifd0-Make", :gchararray, "Apple")
        :ok = MutableImage.set(mut, "exif-ifd3-GPSLatitudeRef", :gchararray, "N")
        :ok = MutableImage.set(mut, "exif-ifd3-GPSLatitude", :gchararray, "42/1 41/1 0/1")

        :ok =
          MutableImage.set(mut, "xmp-data", :VipsBlob, "<x:xmpmeta xmlns:x='adobe:ns:meta/'/>")

        # A Photoshop block with one IPTC field, the city. JPEG only.
        iptc = <<0x1C, 2, 90, 5::16, "Sofia">>
        block = <<"8BIM", 0x0404::16, 0, 0, byte_size(iptc)::32, iptc::binary>>
        :ok = MutableImage.set(mut, "iptc-data", :VipsBlob, "Photoshop 3.0\0" <> block)
      end)

    :ok = VipsImage.write_to_file(photo, path)
    path
  end

  @doc """
  Creates an animated image of three frames, 400x300: black, red, black.
  `format` is `:gif` or `:webp`.
  """
  def create_animated_image(format) do
    name = "animated_#{:erlang.unique_integer([:positive])}.#{format}"
    path = Path.join(System.tmp_dir!(), name)
    [black, red] = for color <- [[0, 0, 0], [255, 0, 0]], do: Image.new!(400, 300, color: color)
    {:ok, frames} = Operation.arrayjoin([black, red, black], across: 1)

    {:ok, frames} =
      VipsImage.mutate(frames, fn mut ->
        :ok = MutableImage.set(mut, "page-height", :gint, 300)
        :ok = MutableImage.set(mut, "delay", :VipsArrayInt, [100, 100, 100])
      end)

    :ok = VipsImage.write_to_file(frames, path)
    path
  end

  @doc """
  Creates a minimal valid PNG file.
  """
  def create_minimal_png(path) do
    # Minimal 1x1 red PNG
    png_data =
      <<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44,
        0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00, 0x00, 0x90,
        0x77, 0x53, 0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41, 0x54, 0x08, 0xD7, 0x63, 0xF8,
        0xCF, 0xC0, 0x00, 0x00, 0x00, 0x03, 0x00, 0x01, 0x00, 0x05, 0xFE, 0xD4, 0xEF, 0x00, 0x00,
        0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82>>

    File.write!(path, png_data)
  end

  @doc """
  Creates a test post model for media association tests.
  """
  def create_test_post(attrs \\ %{}) do
    default_attrs = %{
      id: Ecto.UUID.generate(),
      title: "Test Post"
    }

    struct(PhxMediaLibrary.TestPost, Map.merge(default_attrs, attrs))
  end

  @doc """
  Creates a media record directly in the database.
  """
  def create_media(attrs \\ %{}) do
    default_attrs = %{
      uuid: Ecto.UUID.generate(),
      collection_name: "default",
      name: "test-file",
      file_name: "test-file.jpg",
      mime_type: "image/jpeg",
      disk: "memory",
      size: 1024,
      mediable_type: "posts",
      mediable_id: Ecto.UUID.generate(),
      custom_properties: %{},
      generated_conversions: %{},
      responsive_images: %{},
      order_column: 1
    }

    attrs = Map.merge(default_attrs, Enum.into(attrs, %{}))

    %Media{}
    |> Media.changeset(attrs)
    |> TestRepo.insert!()
  end

  @doc """
  Cleans up temporary test files.
  """
  def cleanup_temp_files(paths) when is_list(paths) do
    Enum.each(paths, &File.rm/1)
  end

  def cleanup_temp_files(path) when is_binary(path) do
    File.rm(path)
  end

  @doc """
  Sets up a temporary directory for file storage tests.
  Returns the path and a cleanup function.
  """
  def setup_temp_storage do
    dir = Path.join(System.tmp_dir!(), "phx_media_test_#{:erlang.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    on_cleanup = fn ->
      File.rm_rf!(dir)
    end

    {dir, on_cleanup}
  end

  @doc """
  A temporary folder of the test's own instead of the system's, where other
  tests leave files.
  """
  def private_tmp_dir do
    previous = System.get_env("TMPDIR")
    dir = Path.join(System.tmp_dir!(), "private_tmp_#{Ecto.UUID.generate()}")
    File.mkdir!(dir)
    System.put_env("TMPDIR", dir)

    ExUnit.Callbacks.on_exit(fn ->
      if previous, do: System.put_env("TMPDIR", previous), else: System.delete_env("TMPDIR")
      File.rm_rf!(dir)
    end)

    dir
  end
end
