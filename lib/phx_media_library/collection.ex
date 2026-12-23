defmodule PhxMediaLibrary.Collection do
  @moduledoc """
  Represents a media collection configuration.

  Collections group related media and can have specific settings like
  allowed file types, storage disk, file limits, and size constraints.
  Declare them in your schema:

      media_collections do
        collection :images, accepts: ~w(image/jpeg image/png), max_size: 10_000_000, webp: true
        collection :avatar, single_file: true, placeholder: :color
        collection :invoices, accepts: ~w(application/pdf), file_naming: :random
      end

  ## Fields

  - `:name`: the collection name atom (e.g. `:images`, `:documents`)
  - `:disk`: storage disk override for this collection
  - `:conversions_disk`: the disk its conversions and their responsive sizes
    are stored on. `nil` (default) uses `config :phx_media_library,
    :conversions_disk`, else the media's own disk
  - `:accepts`: list of accepted MIME types (e.g. `["image/jpeg", "image/png"]`)
  - `:single_file`: when `true`, only one file is kept in this collection (default: `false`)
  - `:max_files`: maximum number of files allowed in the collection
  - `:max_size`: maximum file size in bytes (e.g. `10_000_000` for 10 MB)
  - `:max_pixels`: maximum image size in pixels (width × height), or
    `:infinity`. `nil` (default) uses `config :phx_media_library, :max_image_pixels`
    (100 megapixels unless configured).
  - `:min_width`, `:min_height`, `:max_width`, `:max_height`: image
    dimension limits in pixels, e.g. avatars at least 200 wide; uploads
    outside them are refused (see `PhxMediaLibrary.Model.dimension_limits/2`)
  - `:file_naming`: how stored filenames are chosen: `:semantic`, `:slug`
    or `:random`. `nil` (default) uses `config :phx_media_library, :file_naming`
    (`:semantic` unless configured). See `PhxMediaLibrary.FileName`.
  - `:fallback_url`: URL to use when the collection is empty
  - `:fallback_path`: filesystem path to use when the collection is empty
  - `:verify_content_type`: when `true`, verify file content matches its declared MIME type (default: `true`)
  - `:webp`: WebP conversion override for this collection: `true`/`false` or a
    keyword of knobs (`quality:`, `keep_original:`, `max_dimension:`) deep-merged over the global
    `config :phx_media_library, :webp`. `nil` (default) inherits the global.
  - `:avif`: AVIF override, same shape (`true`/`false`/keyword with
    `quality:`), merged over `config :phx_media_library, :avif`. Off unless
    set; the AVIF is made beside the served file.
  - `:placeholder`: what images show while they load: `:blur` (a tiny
    WebP, 32px on its longest side), `[size: 48]` (the same at another
    size), `:color`
    (the average color) or `false`. `nil` (default) uses
    `config :phx_media_library, :placeholder` (`:blur` unless configured).
  - `:responsive`: responsive-images override, same shape (`true`/`false`/keyword
    with `widths:`), merged over the global `config :phx_media_library, :responsive`.
  - `:formats`: the formats of the collection's conversions and responsive
    variants, in priority order: `[:avif, :webp]`, or with options,
    `[avif: [quality: 50], webp: [quality: 80]]`. `nil` (default) uses
    `config :phx_media_library, :formats`. See `PhxMediaLibrary.Model.formats/4`.
  - `:strip_metadata`: what is removed from the uploaded image itself: a list
    of `:gps`, `:exif` and `:editor_meta`, one of them, `:all`, or `false`. `nil`
    (default) uses `config :phx_media_library, :strip_metadata` (all of them
    unless configured). See `PhxMediaLibrary.Config.strip_metadata/1`.

  """

  defstruct [
    :name,
    :disk,
    :conversions_disk,
    :accepts,
    :single_file,
    :max_files,
    :max_size,
    :max_pixels,
    :min_width,
    :min_height,
    :max_width,
    :max_height,
    :file_naming,
    :fallback_url,
    :fallback_path,
    :verify_content_type,
    :webp,
    :avif,
    :responsive,
    :placeholder,
    :formats,
    :strip_metadata
  ]

  @type override :: boolean() | keyword() | nil

  @type t :: %__MODULE__{
          name: atom(),
          disk: atom() | nil,
          conversions_disk: atom() | nil,
          accepts: [String.t()] | nil,
          single_file: boolean(),
          max_files: pos_integer() | nil,
          max_size: pos_integer() | nil,
          max_pixels: pos_integer() | :infinity | nil,
          min_width: pos_integer() | nil,
          min_height: pos_integer() | nil,
          max_width: pos_integer() | nil,
          max_height: pos_integer() | nil,
          file_naming: PhxMediaLibrary.FileName.strategy() | nil,
          fallback_url: String.t() | nil,
          fallback_path: String.t() | nil,
          verify_content_type: boolean(),
          webp: override(),
          avif: override(),
          responsive: override(),
          placeholder: :blur | :color | false | keyword() | nil,
          formats: PhxMediaLibrary.Config.formats() | nil,
          strip_metadata:
            false | :all | :gps | :exif | :editor_meta | [:gps | :exif | :editor_meta] | nil
        }

  @doc """
  Create a new collection configuration.

  ## Options

  - `:disk` - Storage disk to use
  - `:conversions_disk` - Disk for its conversions (default: global `:conversions_disk`, else the media's own)
  - `:accepts` - List of accepted MIME types
  - `:single_file` - Only keep one file (default: false)
  - `:max_files` - Maximum number of files
  - `:max_size` - Maximum file size in bytes (e.g. `10_000_000` for 10 MB)
  - `:max_pixels` - Maximum image size in pixels, or `:infinity` (default: global `:max_image_pixels`)
  - `:min_width`, `:min_height`, `:max_width`, `:max_height` - Image dimension limits in pixels (default: none)
  - `:file_naming` - `:semantic`, `:slug` or `:random` (default: global `:file_naming`)
  - `:fallback_url` - URL when collection is empty
  - `:fallback_path` - Path when collection is empty
  - `:verify_content_type` - Verify file content matches declared MIME type (default: true)
  - `:webp` - WebP override: `true`/`false`/keyword, merged over global config (default: inherit)
  - `:avif` - AVIF override: `true`/`false`/keyword (`quality:`), merged over global config (default: inherit)
  - `:responsive` - Responsive-images override: `true`/`false`/keyword, merged over global (default: inherit)
  - `:placeholder` - `:blur`, `:color`, `false` or `[size: px]` (default: global `:placeholder`, else `:blur` at 32px)
  - `:formats` - Formats of conversions and variants, in priority order (default: global `:formats`, else `[:webp]`)
  - `:strip_metadata` - A list of `:gps`, `:exif` and `:editor_meta`, one of them, `:all`, or `false` (default: global `:strip_metadata`, else all of them)

  ## Examples

      Collection.new(:images, accepts: ~w(image/jpeg image/png), max_size: 5_000_000)

      Collection.new(:photos, webp: true)

      Collection.new(:hero, webp: [quality: 90, keep_original: false], responsive: [widths: [640, 1280]])

      Collection.new(:avatar, single_file: true, max_size: 2_000_000, min_width: 200, min_height: 200)

      Collection.new(:photos, formats: [avif: [quality: 50], webp: [quality: 80]])

      Collection.new(:documents,
        accepts: ~w(application/pdf),
        max_files: 10,
        max_size: 20_000_000,
        verify_content_type: true
      )

  """
  @spec new(atom(), keyword()) :: t()
  def new(name, opts \\ []) do
    %__MODULE__{
      name: name,
      disk: Keyword.get(opts, :disk),
      conversions_disk: Keyword.get(opts, :conversions_disk),
      accepts: Keyword.get(opts, :accepts),
      single_file: Keyword.get(opts, :single_file, false),
      max_files: Keyword.get(opts, :max_files),
      max_size: Keyword.get(opts, :max_size),
      max_pixels: Keyword.get(opts, :max_pixels),
      min_width: dimension(name, opts, :min_width),
      min_height: dimension(name, opts, :min_height),
      max_width: dimension(name, opts, :max_width),
      max_height: dimension(name, opts, :max_height),
      file_naming: Keyword.get(opts, :file_naming),
      fallback_url: Keyword.get(opts, :fallback_url),
      fallback_path: Keyword.get(opts, :fallback_path),
      verify_content_type: Keyword.get(opts, :verify_content_type, true),
      webp: Keyword.get(opts, :webp),
      avif: Keyword.get(opts, :avif),
      responsive: Keyword.get(opts, :responsive),
      placeholder: Keyword.get(opts, :placeholder),
      formats: formats(name, opts),
      strip_metadata: strip_metadata(name, opts)
    }
  end

  # Checked here, so a typo doesn't wait for the first upload.
  defp strip_metadata(name, opts) do
    value = Keyword.get(opts, :strip_metadata)
    if value != nil, do: PhxMediaLibrary.Config.strip_metadata(value)
    value
  rescue
    e in ArgumentError ->
      reraise ArgumentError, "collection #{inspect(name)}: " <> e.message, __STACKTRACE__
  end

  defp formats(name, opts) do
    with {:ok, value} <- Keyword.fetch(opts, :formats),
         {:error, message} <- PhxMediaLibrary.Config.normalize_formats(value) do
      raise ArgumentError, "collection #{inspect(name)}: " <> message
    else
      {:ok, formats} -> formats
      :error -> nil
    end
  end

  defp dimension(name, opts, key) do
    case Keyword.get(opts, key) do
      value when is_nil(value) or (is_integer(value) and value > 0) ->
        value

      other ->
        raise ArgumentError,
              "collection #{inspect(name)}: #{key} must be a positive integer, got #{inspect(other)}"
    end
  end
end
