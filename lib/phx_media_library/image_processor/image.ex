if Code.ensure_loaded?(Image) do
  defmodule PhxMediaLibrary.ImageProcessor.Image do
    @moduledoc """
    Image processor implementation using the `Image` library.

    The `Image` library provides a high-level API on top of libvips,
    offering excellent performance and memory efficiency.

    This module is only compiled when the `:image` dependency is available.
    If `:image` is not installed, `PhxMediaLibrary.ImageProcessor.Null` is
    used as the default processor instead.
    """

    @behaviour PhxMediaLibrary.ImageProcessor

    alias Vix.Vips.Foreign
    alias Vix.Vips.Image, as: VipsImage

    # Upright, as browsers show it: phones store a portrait photo sideways,
    # with an EXIF orientation that says how to turn it. The sizes and files
    # made from the image are then those of the photo as shown.
    @impl true
    def open(path) do
      with {:ok, image} <- open_file(path), do: upright(image)
    end

    @doc false
    # Image.open/1 takes what follows a "[" for options, also in photo[1].jpg.
    @spec open_file(Path.t()) :: {:ok, VipsImage.t()} | {:error, term()}
    def open_file(path) do
      if String.contains?(path, "[") do
        with {:ok, content} <- File.read(path), do: VipsImage.new_from_buffer(content)
      else
        Image.open(path)
      end
    end

    defp upright(image) do
      case VipsImage.header_value(image, "orientation") do
        {:ok, orientation} when orientation in 2..8 ->
          with {:ok, {upright, _flags}} <- Image.autorotate(image), do: {:ok, upright}

        _upright_or_none ->
          {:ok, image}
      end
    end

    @impl true
    def apply_conversion(image, %PhxMediaLibrary.Conversion{} = conversion) do
      image
      |> maybe_resize(conversion)
      |> maybe_set_quality(conversion)
    end

    @impl true
    def save(image, path, opts \\ []) do
      format = opts[:format] || format_from_path(path)
      quality = opts[:quality]
      write_opts = write_opts_for_format(format, quality)

      # What a camera or an editor adds (GPS position, serial number, XMP)
      # stays out of the files made from the original, which are public more
      # often than not. A color profile the pixels need is kept.
      Image.write(image, path, [strip_metadata: true] ++ write_opts)
    end

    defp write_opts_for_format(format, quality) when format in [:jpg, :jpeg] do
      [suffix: ".jpg", quality: quality || 85]
    end

    defp write_opts_for_format(:png, _quality), do: [suffix: ".png"]

    defp write_opts_for_format(:webp, quality) do
      [suffix: ".webp", quality: quality || 80]
    end

    defp write_opts_for_format(_format, nil), do: []
    defp write_opts_for_format(_format, quality), do: [quality: quality]

    # libvips picks a saver by extension; AVIF needs one built with libheif.
    @impl true
    def supports_format?(format) do
      match?({:ok, _saver}, Foreign.find_save("probe.#{format}"))
    end

    @impl true
    def dimensions(image) do
      {:ok, {Image.width(image), Image.height(image)}}
    end

    @impl true
    def tiny_placeholder(image), do: tiny_placeholder(image, 32)

    # A WebP without EXIF or color profile, `size` on its longest side
    # (Image.thumbnail/2): at 32px, about 260 bytes on
    # product photos (docs/ideas/placeholders.md). It has to be in sRGB:
    # `strip_metadata` keeps any other profile, which is about 500 bytes.
    @impl true
    def tiny_placeholder(image, size) do
      with {:ok, tiny} <- Image.thumbnail(image, size),
           {:ok, tiny} <- Image.to_colorspace(tiny, :srgb),
           {:ok, buffer} <- Image.write(tiny, :memory, suffix: ".webp", strip_metadata: true) do
        {:ok,
         %{
           data_uri: "data:image/webp;base64," <> Base.encode64(buffer),
           width: Image.width(tiny),
           height: Image.height(tiny)
         }}
      end
    end

    @impl true
    def has_alpha?(image), do: Image.has_alpha?(image)

    # A GIF or WebP opens as its first frame; the header counts them all.
    @impl true
    def animated?(image) do
      match?({:ok, pages} when pages > 1, VipsImage.header_value(image, "n-pages"))
    end

    @impl true
    def average_color(image) do
      # Image.average/1 weights by alpha (transparent pixels don't count)
      # and returns one value per color band.
      case Image.average(image) do
        {:ok, [gray]} -> {:ok, hex_color([gray, gray, gray])}
        {:ok, [r, g, b | _]} -> {:ok, hex_color([r, g, b])}
        {:error, _} = error -> error
      end
    end

    defp hex_color(rgb), do: "#" <> Enum.map_join(rgb, &hex_byte/1)

    defp hex_byte(value) do
      value
      |> round()
      |> max(0)
      |> min(255)
      |> Integer.to_string(16)
      |> String.pad_leading(2, "0")
      |> String.downcase()
    end

    # Private functions

    # libvips' documented way to constrain one side only: make the other huge.
    @unbounded 10_000_000

    defp maybe_resize(image, %{width: nil, height: nil}), do: {:ok, image}

    # One side given: scale to it and keep the aspect ratio (`fit` needs a box).
    defp maybe_resize(image, %{width: w, height: nil}),
      do: Image.thumbnail(image, w, height: @unbounded)

    defp maybe_resize(image, %{width: nil, height: h}),
      do: Image.thumbnail(image, @unbounded, height: h)

    defp maybe_resize(image, %{width: w, height: h, fit: fit, crop: {x, y}})
         when fit in [:cover, :crop],
         do: crop_around(image, {w, h}, {x, y})

    defp maybe_resize(image, %{width: w, height: h, fit: fit, crop: crop})
         when fit in [:cover, :crop] and crop in [:attention, :entropy],
         do: Image.thumbnail(image, w, height: h, fit: :cover, crop: crop)

    defp maybe_resize(image, %{width: w, height: h, fit: :crop}) do
      Image.thumbnail(image, w, height: h, fit: :cover, crop: :center)
    end

    defp maybe_resize(image, %{width: w, height: h, fit: fit})
         when fit in [:contain, :cover, :fill] do
      Image.thumbnail(image, w, height: h, fit: fit)
    end

    defp maybe_resize(image, %{width: w, height: h}) do
      Image.thumbnail(image, w, height: h)
    end

    # Scaled to cover the box, then cut out with the point as near its middle
    # as the edges allow.
    defp crop_around(image, {width, height}, {x, y}) do
      scale = max(width / Image.width(image), height / Image.height(image))
      full_width = max(width, round(Image.width(image) * scale))
      full_height = max(height, round(Image.height(image) * scale))

      with {:ok, full} <- Image.thumbnail(image, full_width, height: full_height, fit: :fill) do
        left = start(x, width, full_width)
        Image.crop(full, left, start(y, height, full_height), width, height)
      end
    end

    defp start(point, size, full),
      do: round(point * full - size / 2) |> max(0) |> min(full - size)

    defp maybe_set_quality({:ok, image}, %{quality: nil}), do: {:ok, image}
    defp maybe_set_quality({:ok, image}, %{quality: _quality}), do: {:ok, image}
    defp maybe_set_quality({:error, _} = error, _), do: error
    defp maybe_set_quality(image, _), do: {:ok, image}

    # Extensions come from filenames, so never turn them into atoms: unknown
    # ones would fill the atom table, which is never garbage collected.
    @formats %{
      "jpg" => :jpg,
      "jpeg" => :jpg,
      "png" => :png,
      "webp" => :webp,
      "avif" => :avif,
      "gif" => :gif,
      "tif" => :tiff,
      "tiff" => :tiff,
      "heic" => :heic,
      "heif" => :heif
    }

    defp format_from_path(path) do
      extension = path |> Path.extname() |> String.downcase() |> String.trim_leading(".")
      Map.get(@formats, extension, :unknown)
    end
  end
end
