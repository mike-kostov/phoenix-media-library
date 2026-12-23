defmodule PhxMediaLibrary.Conversion do
  @moduledoc """
  Represents an image conversion configuration.

  Conversions define how to transform images (resize, crop, etc.)
  and can be limited to specific collections. Declare them in your schema:

      media_conversions do
        convert :thumb, width: 150, height: 150, fit: :cover
        convert :preview, width: 800, quality: 85
        convert :og, width: 1200, height: 630, fit: :cover, format: :jpg, collections: [:images]
        convert :card, width: 600, formats: [avif: [quality: 50], webp: [quality: 80]]
        convert :face, width: 200, height: 200, fit: :cover, crop: :attention
      end
  """

  defstruct [
    :name,
    :width,
    :height,
    :fit,
    :crop,
    :quality,
    :format,
    :formats,
    :collections,
    :queued
  ]

  @type fit :: :contain | :cover | :fill | :crop
  @type crop :: :center | :attention | :entropy | {x :: number(), y :: number()}
  @type format :: :jpg | :png | :webp | :avif | :original

  @type t :: %__MODULE__{
          name: atom(),
          width: pos_integer() | nil,
          height: pos_integer() | nil,
          fit: fit(),
          crop: crop() | nil,
          quality: 1..100 | nil,
          format: format() | nil,
          formats: PhxMediaLibrary.Config.formats() | nil,
          collections: [atom()],
          queued: boolean()
        }

  @doc """
  Create a new conversion configuration.

  ## Options

  - `:width` - Target width in pixels
  - `:height` - Target height in pixels
  - `:fit` - Resize strategy (`:contain`, `:cover`, `:fill`, `:crop`)
  - `:crop` - What `fit: :cover` and `:crop` keep of an image with another
    shape: `:center` (default), `:attention` (what draws the eye: skin tones,
    strong colors, detail), `:entropy` (the most detail), or a point as
    fractions of the width and height, e.g. `{0.5, 0.0}` for the top. An
    image's own point wins (`PhxMediaLibrary.set_focal_point/2`)
  - `:quality` - Output quality for JPEG/WebP (1-100)
  - `:format` - Output format (`:jpg`, `:png`, `:webp`, `:avif`, `:original`); without it, WebP (never AVIF unless asked)
  - `:formats` - Output formats in priority order, with options:
    `[avif: [quality: 50], webp: []]`; wins over the collection's. `format: x`
    is `formats: [x]`. See `PhxMediaLibrary.Model.formats/4`
  - `:collections` - Only apply to these collections (default: all)
  - `:queued` - Process asynchronously (default: true)

  """
  @spec new(atom(), keyword()) :: t()
  def new(name, opts) do
    %__MODULE__{
      name: name,
      width: Keyword.get(opts, :width),
      height: Keyword.get(opts, :height),
      fit: Keyword.get(opts, :fit, :contain),
      crop: crop(name, opts),
      quality: Keyword.get(opts, :quality),
      format: Keyword.get(opts, :format),
      formats: formats(name, opts),
      collections: Keyword.get(opts, :collections, []),
      queued: Keyword.get(opts, :queued, true)
    }
  end

  @doc """
  Whether the conversion fills its box and so cuts off what doesn't fit:
  `fit: :cover` or `:crop`, with a width and a height.

  ## Examples

      iex> PhxMediaLibrary.Conversion.new(:thumb, width: 150, height: 150, fit: :cover)
      ...> |> PhxMediaLibrary.Conversion.cropped?()
      true

      iex> PhxMediaLibrary.Conversion.new(:preview, width: 800)
      ...> |> PhxMediaLibrary.Conversion.cropped?()
      false

  """
  @spec cropped?(t()) :: boolean()
  def cropped?(%__MODULE__{width: width, height: height, fit: fit}),
    do: width != nil and height != nil and fit in [:cover, :crop]

  @doc """
  Whether `point` is a place in an image: `{x, y}`, both from 0 to 1, as
  fractions of its width and height from the top left.

  ## Examples

      iex> PhxMediaLibrary.Conversion.point?({0.3, 0.2})
      true

      iex> PhxMediaLibrary.Conversion.point?({300, 200})
      false

  """
  @spec point?(term()) :: boolean()
  def point?({x, y}) when is_number(x) and is_number(y),
    do: x >= 0 and x <= 1 and y >= 0 and y <= 1

  def point?(_other), do: false

  # Checked here, so a typo doesn't wait for the first upload.
  defp crop(name, opts) do
    crop = Keyword.get(opts, :crop)

    cond do
      crop == nil ->
        nil

      not (crop in [:center, :attention, :entropy] or point?(crop)) ->
        raise ArgumentError,
              "conversion #{inspect(name)}: crop: must be :center, :attention, :entropy or " <>
                "{x, y} with both from 0 to 1, got #{inspect(crop)}"

      opts[:width] == nil or opts[:height] == nil or opts[:fit] not in [:cover, :crop] ->
        raise ArgumentError,
              "conversion #{inspect(name)}: crop: needs width:, height: and fit: :cover; " <>
                "without them nothing is cut off"

      true ->
        crop
    end
  end

  defp formats(name, opts) do
    value =
      case {Keyword.fetch(opts, :formats), Keyword.fetch(opts, :format)} do
        {{:ok, _}, {:ok, _}} -> {:error, "set format: or formats:, not both"}
        {{:ok, formats}, :error} -> PhxMediaLibrary.Config.normalize_formats(formats)
        {:error, {:ok, format}} -> PhxMediaLibrary.Config.normalize_formats([format])
        {:error, :error} -> {:ok, nil}
      end

    case value do
      {:ok, formats} -> formats
      {:error, message} -> raise ArgumentError, "conversion #{inspect(name)}: " <> message
    end
  end
end
