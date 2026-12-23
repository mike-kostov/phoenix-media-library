defmodule PhxMediaLibrary.Config do
  @moduledoc """
  Reads PhxMediaLibrary's application config. Every setting has a default;
  only `:repo` is required.

      # config/config.exs
      config :phx_media_library,
        repo: MyApp.Repo,
        default_disk: :local,
        disks: [
          local: [adapter: PhxMediaLibrary.Storage.Disk, root: "priv/static/uploads", base_url: "/uploads"]
        ],
        file_naming: :semantic,
        webp: [quality: 82],
        placeholder: :blur

  Collections override the image settings for themselves (see
  `PhxMediaLibrary.Collection`), which win over these globals.

  ## Settings

  | Key | Default | What it does |
  |---|---|---|
  | `:repo` | required | Your `Ecto.Repo` |
  | `:default_disk` | `:local` | The disk media is stored on, unless a collection or upload says otherwise |
  | `:conversions_disk` | the media's own | The disk conversions and their responsive sizes are stored on, unless a collection or upload says otherwise |
  | `:disks` | none | Named disks: `adapter:` plus its options (`PhxMediaLibrary.Storage.Disk`, `PhxMediaLibrary.Storage.S3`, ...) |
  | `:mediable_id_type` | `:binary_id` | Column type of `mediable_id`: `:binary_id`, `:integer` or `:string` |
  | `:file_naming` | `:semantic` | Stored filenames: `:semantic`, `:slug` or `:random` (`PhxMediaLibrary.FileName`) |
  | `:webp` | off | `true` or `[quality:, keep_original:, max_dimension:]` |
  | `:avif` | off | `true` or `[quality:]` |
  | `:formats` | `[:webp]` | Formats of conversions and responsive variants, in priority order: `[:avif, :webp]`, `[avif: [quality: 50], webp: [quality: 80]]` |
  | `:placeholder` | `:blur` | `:blur`, `:color`, `false` or `[size: px]` |
  | `:responsive_images` | `[enabled: true, widths: [320, 640, 960, 1280, 1920]]` | Widths for `srcset`; `enabled: false` turns variants off everywhere |
  | `:max_image_pixels` | `100_000_000` | Largest image accepted, in pixels |
  | `:async_processor` | `PhxMediaLibrary.AsyncProcessor.Task` | Background work: `Task`, `Oban` or `Inline` |
  | `:image_processor` | `PhxMediaLibrary.ImageProcessor.Image` when `:image` is installed | Image backend |
  | `:video_processor` | FFmpeg when installed | Poster frames for videos |
  | `:document_renderer` | `pdftoppm` or libvips when they read PDFs | PDF thumbnails (`PhxMediaLibrary.DocumentRenderer`) |
  | `:path_generator` | `PhxMediaLibrary.PathGenerator.Default` | Storage path layout |
  | `:mime_detector` | `PhxMediaLibrary.MimeDetector.Default` | Content-based type detection |
  | `:extract_metadata` | `true` | Dimensions and EXIF on upload |
  | `:soft_deletes` | `false` | Keep deleted media until purged |
  | `:secret_key_base` | none | Signs disk download URLs (or set it per disk) |
  | `:download_base_url` | none | Where `PhxMediaLibrary.Plug.MediaDownload` is mounted (or per disk) |
  | `:model_registry` | `%{}` | `%{"posts" => MyApp.Post}`, to skip module scanning |
  """

  alias PhxMediaLibrary.VideoProcessor

  @doc """
  Get the configured Ecto repo.
  """
  @spec repo() :: module()
  def repo do
    Application.fetch_env!(:phx_media_library, :repo)
  end

  @doc """
  Get the default storage disk name.
  """
  @spec default_disk() :: atom()
  def default_disk do
    Application.get_env(:phx_media_library, :default_disk, :local)
  end

  @doc """
  The disk conversions are stored on, or `nil` for the media's own.

  ## Examples

      PhxMediaLibrary.Config.conversions_disk()
      #=> :public

  """
  @spec conversions_disk() :: atom() | nil
  def conversions_disk, do: Application.get_env(:phx_media_library, :conversions_disk)

  @doc """
  Get configuration for a specific disk.
  """
  @spec disk_config(atom() | String.t()) :: keyword()
  def disk_config(disk_name) do
    disks = Application.get_env(:phx_media_library, :disks, default_disks())
    disk_key = resolve_disk_key(disk_name, disks)
    lookup_disk(disk_key, disks)
  end

  defp resolve_disk_key(name, _disks) when is_atom(name), do: name

  defp resolve_disk_key(name, disks) when is_binary(name) do
    # Try to find a matching atom key without creating new atoms.
    # This avoids the String.to_existing_atom crash when the atom
    # hasn't been referenced yet in the running system.
    Enum.find_value(disks, fn {k, _v} ->
      if Atom.to_string(k) == name, do: k
    end)
  end

  defp resolve_disk_key(_name, _disks), do: nil

  defp lookup_disk(nil, disks) do
    raise "Unknown disk: nil. Available disks: #{inspect(Keyword.keys(disks))}"
  end

  defp lookup_disk(key, disks) do
    case Keyword.get(disks, key) do
      nil ->
        raise "Unknown disk: #{inspect(key)}. Available disks: #{inspect(Keyword.keys(disks))}"

      config ->
        config
    end
  end

  @doc """
  Get the storage adapter module for a disk.
  """
  @spec storage_adapter(atom() | String.t()) :: struct()
  def storage_adapter(disk_name) do
    config = disk_config(disk_name)
    adapter = Keyword.fetch!(config, :adapter)

    # Return a wrapper that passes config to each call
    %PhxMediaLibrary.StorageWrapper{
      adapter: adapter,
      config: config
    }
  end

  @doc """
  Get the async processor module.
  """
  @spec async_processor() :: module()
  def async_processor do
    Application.get_env(:phx_media_library, :async_processor, PhxMediaLibrary.AsyncProcessor.Task)
  end

  @doc """
  Get the configured path generator module.

  The path generator controls how storage paths are constructed for media
  files and conversions. Any module that implements the
  `PhxMediaLibrary.PathGenerator` behaviour can be used here.

  Built-in generators:

    * `PhxMediaLibrary.PathGenerator.Default`: `{type}/{id}/{uuid}/{filename}` (default)
    * `PhxMediaLibrary.PathGenerator.Flat`: `{uuid}/{filename}`
    * `PhxMediaLibrary.PathGenerator.DateBased`: `{year}/{month}/{day}/{type}/{id}/{uuid}/{filename}`
    * `PhxMediaLibrary.PathGenerator.Tenant`: `{tenant_id}/{type}/{id}/{uuid}/{filename}`

  ## Configuration

      config :phx_media_library,
        path_generator: PhxMediaLibrary.PathGenerator.DateBased

  """
  @spec path_generator() :: module()
  def path_generator do
    Application.get_env(
      :phx_media_library,
      :path_generator,
      PhxMediaLibrary.PathGenerator.Default
    )
  end

  @doc """
  Get the image processor module.

  Defaults to `PhxMediaLibrary.ImageProcessor.Image` when the `:image`
  library is available, otherwise falls back to
  `PhxMediaLibrary.ImageProcessor.Null` which returns clear error messages
  guiding the developer to install an image processing library.
  """
  @spec image_processor() :: module()
  def image_processor do
    Application.get_env(
      :phx_media_library,
      :image_processor,
      default_image_processor()
    )
  end

  defp default_image_processor do
    if Code.ensure_loaded?(Image) do
      PhxMediaLibrary.ImageProcessor.Image
    else
      PhxMediaLibrary.ImageProcessor.Null
    end
  end

  @doc """
  Get the video processor module.

  Defaults to `PhxMediaLibrary.VideoProcessor.FFmpeg` when both `ffprobe`
  and `ffmpeg` executables are found on `$PATH`, otherwise falls back to
  `PhxMediaLibrary.VideoProcessor.Null`.

  When FFmpeg is available, video metadata (duration, dimensions, codec, fps)
  is extracted automatically on every video upload and a JPEG poster frame is
  stored alongside the video file.

  ## Configuration

      config :phx_media_library,
        video_processor: MyApp.CustomVideoProcessor

  """
  @spec video_processor() :: module()
  def video_processor do
    Application.get_env(
      :phx_media_library,
      :video_processor,
      default_video_processor()
    )
  end

  @doc """
  The document renderer for PDF thumbnails: `config :phx_media_library,
  document_renderer:`, else the first available of
  `PhxMediaLibrary.DocumentRenderer.Vips` and
  `PhxMediaLibrary.DocumentRenderer.Pdftoppm`, else
  `PhxMediaLibrary.DocumentRenderer.Null`.

  ## Examples

      PhxMediaLibrary.Config.document_renderer()
      #=> PhxMediaLibrary.DocumentRenderer.Pdftoppm

  """
  @spec document_renderer() :: module()
  def document_renderer do
    Application.get_env(:phx_media_library, :document_renderer) ||
      Enum.find(
        [PhxMediaLibrary.DocumentRenderer.Vips, PhxMediaLibrary.DocumentRenderer.Pdftoppm],
        PhxMediaLibrary.DocumentRenderer.Null,
        &(Code.ensure_loaded?(&1) and &1.available?())
      )
  end

  defp default_video_processor do
    if VideoProcessor.FFmpeg.available?() do
      VideoProcessor.FFmpeg
    else
      VideoProcessor.Null
    end
  end

  @doc """
  Get responsive images configuration.
  """
  @spec responsive_images_config() :: keyword()
  def responsive_images_config do
    Application.get_env(:phx_media_library, :responsive_images, [])
  end

  @doc """
  Check if responsive images are enabled.
  """
  @spec responsive_images_enabled?() :: boolean()
  def responsive_images_enabled? do
    Keyword.get(responsive_images_config(), :enabled, true)
  end

  @doc """
  Get the widths to generate for responsive images.
  """
  @spec responsive_image_widths() :: [pos_integer()]
  def responsive_image_widths do
    Keyword.get(responsive_images_config(), :widths, [320, 640, 960, 1280, 1920])
  end

  @doc """
  Check if tiny placeholders should be generated.
  """
  @spec tiny_placeholders_enabled?() :: boolean()
  def tiny_placeholders_enabled? do
    Keyword.get(responsive_images_config(), :tiny_placeholder, true)
  end

  # ── WebP conversion (0.8) ───────────────────────────────────────────────────

  @webp_defaults [enabled: false, quality: 82, keep_original: true, max_dimension: nil]

  @doc """
  Global WebP config (`config :phx_media_library, :webp`): `true`,
  `false` or a keyword, as a keyword.

  ## Examples

      PhxMediaLibrary.Config.webp_config()
      #=> [enabled: true]

  """
  @spec webp_config() :: keyword()
  def webp_config do
    case Application.get_env(:phx_media_library, :webp, []) do
      true -> [enabled: true]
      false -> [enabled: false]
      keyword -> keyword
    end
  end

  @doc """
  Resolve the effective WebP settings for a collection.

  Merges the per-collection `webp:` override (a `boolean`, `keyword`, or `nil`)
  over the global `:webp` config over the library defaults. A keyword override
  implies `enabled: true` unless it says otherwise. Returns a keyword with
  `:enabled`, `:quality`, `:keep_original`, `:max_dimension`. WebP requires the `:image` library.
  `:enabled` is forced `false` when it is not loaded.
  """
  @spec resolve_webp(boolean() | keyword() | nil) :: keyword()
  def resolve_webp(override) do
    @webp_defaults
    |> merge_override(webp_config(), override)
    |> require_image_lib()
  end

  @avif_defaults [enabled: false, quality: nil]

  @formats [:avif, :webp, :jpg, :png, :original]

  @typedoc "A normalized `formats:` list: each format with its options, in priority order."
  @type formats :: [{:avif | :webp | :jpg | :png | :original, keyword()}]

  @doc """
  Normalize a `formats:` value: atoms, or formats with options
  (`quality:`), in priority order. `:jpeg` is `:jpg`; `:original` is the
  uploaded file's format.

  ## Examples

      iex> PhxMediaLibrary.Config.normalize_formats([:avif, webp: [quality: 80]])
      {:ok, [avif: [], webp: [quality: 80]]}

      iex> PhxMediaLibrary.Config.normalize_formats([:gif])
      {:error, "formats: [:gif]: unknown format :gif; use :avif, :webp, :jpg, :png or :original"}

  """
  @spec normalize_formats(term()) :: {:ok, formats()} | {:error, String.t()}
  def normalize_formats(value) when is_list(value) and value != [] do
    normalized = Enum.map(value, &normalize_format/1)

    cond do
      error = Enum.find(normalized, &match?({:error, _}, &1)) ->
        {:error, "formats: #{inspect(value)}: " <> elem(error, 1)}

      length(Enum.uniq_by(normalized, &elem(&1, 0))) != length(normalized) ->
        {:error, "formats: #{inspect(value)}: a format is listed twice"}

      true ->
        {:ok, normalized}
    end
  end

  def normalize_formats(value),
    do: {:error, "formats: must be a non-empty list, got #{inspect(value)}"}

  defp normalize_format({format, opts}) when is_list(opts) do
    with {format, []} <- normalize_format(format),
         :ok <- format_options(format, opts) do
      {format, opts}
    end
  end

  defp normalize_format(:jpeg), do: {:jpg, []}
  defp normalize_format(format) when format in @formats, do: {format, []}

  defp normalize_format(other) do
    {:error, "unknown format #{inspect(other)}; use :avif, :webp, :jpg, :png or :original"}
  end

  defp format_options(format, opts) do
    case Keyword.pop(opts, :quality) do
      {quality, []} when is_nil(quality) or quality in 1..100 ->
        :ok

      {_quality, []} ->
        {:error, "quality of #{inspect(format)} must be 1..100"}

      {_quality, other} ->
        {:error, "unknown options #{inspect(Keyword.keys(other))} for #{inspect(format)}"}
    end
  end

  @doc """
  Like `normalize_formats/1`, but raises `ArgumentError` on an invalid
  value: a configuration error.

  ## Examples

      iex> PhxMediaLibrary.Config.normalize_formats!([:avif, :webp])
      [avif: [], webp: []]

  """
  @spec normalize_formats!(term()) :: formats()
  def normalize_formats!(value) do
    case normalize_formats(value) do
      {:ok, formats} -> formats
      {:error, message} -> raise ArgumentError, message
    end
  end

  @doc """
  The global `config :phx_media_library, formats:`, normalized, or `nil`
  when unset (see `PhxMediaLibrary.Model.formats/4` for the defaults).
  Raises `ArgumentError` when it is invalid.

  ## Examples

      PhxMediaLibrary.Config.formats()
      #=> [avif: [quality: 50], webp: []]

  """
  @spec formats() :: formats() | nil
  def formats do
    case Application.fetch_env(:phx_media_library, :formats) do
      {:ok, value} -> normalize_formats!(value)
      :error -> nil
    end
  end

  @doc "Global AVIF config (`config :phx_media_library, :avif`)."
  @spec avif_config() :: keyword()
  def avif_config do
    case Application.get_env(:phx_media_library, :avif, []) do
      true -> [enabled: true]
      false -> [enabled: false]
      keyword -> Keyword.put_new(keyword, :enabled, keyword != [])
    end
  end

  @doc """
  Resolve the effective AVIF settings for a collection.

  Same merge semantics as `resolve_webp/1`, over the global `:avif` config
  (`true`, `false` or a keyword). Returns a keyword with `:enabled` and
  `:quality` (`nil`: the image processor's default).
  """
  @spec resolve_avif(boolean() | keyword() | nil) :: keyword()
  def resolve_avif(override) do
    @avif_defaults
    |> merge_override(avif_config(), override)
    |> require_image_lib()
  end

  @doc """
  The image placeholder settings for a collection, as `[type:, size:]`:
  its `placeholder:` override, over the global
  `config :phx_media_library, placeholder:`, over `[type: :blur, size: 32]`.

  Each level is `:blur`, `:color`, `false` or a keyword such as
  `[size: 48]` (a keyword means `:blur` unless it sets `:type`).
  `responsive_images: [tiny_placeholder: false]`, the setting before 0.9,
  still turns placeholders off. Placeholders need the `:image` library;
  without it, the type is `false`.

  ## Examples

      PhxMediaLibrary.Config.resolve_placeholder([size: 48])
      #=> [type: :blur, size: 48]

  """
  @spec resolve_placeholder(atom() | keyword() | nil) :: keyword()
  def resolve_placeholder(override) do
    global =
      case Application.fetch_env(:phx_media_library, :placeholder) do
        {:ok, value} -> placeholder_keyword(value)
        :error -> if tiny_placeholders_enabled?(), do: [], else: [type: false]
      end

    settings =
      [type: :blur, size: 32]
      |> Keyword.merge(global)
      |> Keyword.merge(placeholder_keyword(override))

    if Code.ensure_loaded?(Image), do: settings, else: Keyword.put(settings, :type, false)
  end

  defp placeholder_keyword(nil), do: []
  defp placeholder_keyword(type) when type in [:blur, :color, false], do: [type: type]

  defp placeholder_keyword(keyword) when is_list(keyword),
    do: Keyword.put_new(keyword, :type, :blur)

  @strip_metadata [:gps, :exif, :editor_meta]

  @doc """
  What is removed from the images an app stores: a collection's
  `strip_metadata:`, else the global one, else all of it, which is the same as

      config :phx_media_library, strip_metadata: [:gps, :exif, :editor_meta]

  A list of any of these, one of them, `:all` for all of them, or `false` for
  none:

    * `:gps`: the GPS position, in EXIF and XMP, and the video of a motion
      photo, which has one too
    * `:exif`: the camera, the dates and everything else in EXIF, its GPS
      position included
    * `:editor_meta`: what editors such as Photoshop leave: XMP, IPTC, comments.
      EXIF stays

  What the photo needs to look right always stays: how it is turned, its color
  profile, and its HDR gain map. Raises `ArgumentError` for other values.

  ## Examples

      iex> PhxMediaLibrary.Config.strip_metadata(:all)
      [:gps, :exif, :editor_meta]

      iex> PhxMediaLibrary.Config.strip_metadata([:gps, :editor_meta])
      [:gps, :editor_meta]

      iex> PhxMediaLibrary.Config.strip_metadata(false)
      []

  """
  @spec strip_metadata(false | atom() | [atom()] | nil) :: [:gps | :exif | :editor_meta]
  def strip_metadata(override \\ nil)

  def strip_metadata(nil) do
    case Application.get_env(:phx_media_library, :strip_metadata) do
      nil -> @strip_metadata
      value -> strip_metadata(value)
    end
  end

  def strip_metadata(false), do: []
  def strip_metadata(:all), do: @strip_metadata
  def strip_metadata(part) when part in @strip_metadata, do: [part]

  def strip_metadata(parts) do
    if is_list(parts) and Enum.all?(parts, &(&1 in @strip_metadata)) do
      Enum.uniq(parts)
    else
      raise ArgumentError,
            "strip_metadata: must be a list of :gps, :exif and :editor_meta, one of them, :all or " <>
              "false, got #{inspect(parts)}"
    end
  end

  @doc """
  Resolve the effective responsive-images settings for a collection.

  Same merge semantics as `resolve_webp/1`, over the existing `:responsive_images`
  global config. Returns a keyword with `:enabled`, `:widths`, `:tiny_placeholder`.
  """
  @spec resolve_responsive(boolean() | keyword() | nil) :: keyword()
  def resolve_responsive(override) do
    defaults = [
      enabled: false,
      widths: [320, 640, 960, 1280, 1920],
      tiny_placeholder: true
    ]

    defaults
    |> merge_override(responsive_images_config(), override)
    |> require_image_lib()
  end

  # global over defaults; then apply the per-collection override
  defp merge_override(defaults, global, override) do
    base = Keyword.merge(defaults, global)

    case override do
      nil -> base
      true -> Keyword.put(base, :enabled, true)
      false -> Keyword.put(base, :enabled, false)
      kw when is_list(kw) -> Keyword.merge(base, Keyword.put_new(kw, :enabled, true))
    end
  end

  defp require_image_lib(settings) do
    if Keyword.get(settings, :enabled, false) and not Code.ensure_loaded?(Image) do
      Keyword.put(settings, :enabled, false)
    else
      settings
    end
  end

  @doc """
  Check if blurhash generation is enabled.

  Blurhash requires the `:image` library to be available. Even when enabled
  in config, this returns `false` if the library is not loaded.

  ## Configuration

      config :phx_media_library,
        responsive_images: [
          enabled: true,
          blurhash: true   # enable blurhash generation
        ]

  """
  @spec blurhash_enabled?() :: boolean()
  def blurhash_enabled? do
    Keyword.get(responsive_images_config(), :blurhash, false) and
      Code.ensure_loaded?(Image)
  end

  @doc """
  How stored filenames are chosen: `:semantic` (default), `:slug` or
  `:random`. A collection's `file_naming:` overrides it. See
  `PhxMediaLibrary.FileName` for what each produces.

  ## Configuration

      config :phx_media_library, file_naming: :slug

  """
  @spec file_naming() :: PhxMediaLibrary.FileName.strategy()
  def file_naming do
    Application.get_env(:phx_media_library, :file_naming, :semantic)
  end

  @default_max_image_pixels 100_000_000

  @doc """
  Maximum image size in pixels (width × height) accepted on upload.

  Decoding takes about 4 bytes per pixel, and a tiny compressed PNG can
  declare 40000 × 40000 pixels, which is gigabytes once decoded. Larger images are
  rejected before anything decodes them. Defaults to 100 megapixels; a
  collection's `max_pixels:` overrides it. `:infinity` disables the check.

  ## Configuration

      config :phx_media_library, max_image_pixels: 50_000_000

  """
  @spec max_image_pixels() :: pos_integer() | :infinity
  def max_image_pixels do
    Application.get_env(:phx_media_library, :max_image_pixels, @default_max_image_pixels)
  end

  @doc """
  Return the global HMAC secret key used for signing local-disk URLs.

  This can be overridden per-disk via the `:secret_key_base` key in the disk
  config. Returns `nil` when not configured.

  ## Configuration

      config :phx_media_library, secret_key_base: "long-random-secret"

  """
  @spec secret_key_base() :: String.t() | nil
  def secret_key_base do
    Application.get_env(:phx_media_library, :secret_key_base)
  end

  @doc """
  Get the configured mediable_id field type.

  Controls the Ecto field type used for `mediable_id` in the `Media` schema,
  allowing the library to store associations to models with integer, UUID, or
  string primary keys.

  Supported values: `:binary_id` (default), `:integer`, `:string`.

  ## Configuration

      config :phx_media_library, mediable_id_type: :integer

  """
  @spec mediable_id_type() :: :binary_id | :integer | :string
  def mediable_id_type do
    Application.get_env(:phx_media_library, :mediable_id_type, :binary_id)
  end

  @doc """
  Return the global base URL where `PhxMediaLibrary.Plug.MediaDownload` is
  mounted.

  This can be overridden per-disk via the `:download_base_url` key in the
  disk config. Returns `nil` when not configured.

  ## Configuration

      config :phx_media_library, download_base_url: "/media"

  """
  @spec download_base_url() :: String.t() | nil
  def download_base_url do
    Application.get_env(:phx_media_library, :download_base_url)
  end

  # Default disk configuration
  defp default_disks do
    [
      local: [
        adapter: PhxMediaLibrary.Storage.Disk,
        root: "priv/static/uploads",
        base_url: "/uploads"
      ]
    ]
  end
end
