defmodule PhxMediaLibrary.Pipeline do
  @moduledoc """
  The steps that derive everything else from a media item's original file:
  metadata, the served WebP, responsive variants and conversions, plus
  dropping the original under WebP `keep_original: false` and renaming
  files to the collection's naming strategy.

  Uploads (`PhxMediaLibrary.MediaAdder`) run these steps on the file just
  uploaded; repairs (the mix tasks) run the same steps on stored media. Each
  step resolves its settings through `PhxMediaLibrary.Model`, so an upload
  and a later repair produce the same result.

  ## Common options

    * `:model`: the model struct or module. Uploads pass it; otherwise the
      model is found from the media's `mediable_type` via
      `PhxMediaLibrary.ModelRegistry`.
    * `:source`: a local path to the original. Uploads pass the uploaded
      temp file; otherwise the original is read from storage (fetched into a
      temporary file for S3, see `PhxMediaLibrary.LocalSource`).
    * `:write`: `false` stores the step's files but only applies its
      changes to the returned media, without writing the row, so a caller
      can collect several steps and write once (uploads do; repairs write
      per step). Default `true`.

  Steps return `{:ok, media}` (or `:ok`), `{:skip, reason}` when the step
  doesn't apply to this media, or `{:error, reason}`.
  """

  require Logger

  alias PhxMediaLibrary.{
    Avif,
    Config,
    Conversions,
    FileMetadata,
    FileName,
    LocalSource,
    Media,
    MetadataExtractor,
    Model,
    PathGenerator,
    ResponsiveImages,
    StorageWrapper,
    Webp
  }

  @typedoc "The outcome of a step."
  @type result :: {:ok, Media.t()} | {:skip, atom()} | {:error, term()}

  @doc """
  Extract metadata (dimensions, EXIF, ...) from the original and store it.

  What was extracted replaces the same keys; others, such as
  `"original_file_name"`, are kept.

  ## Examples

      {:ok, media} = PhxMediaLibrary.Pipeline.metadata(media)

  """
  @spec metadata(Media.t(), keyword()) :: result()
  def metadata(%Media{} = media, opts \\ []) do
    # The file itself, not a PDF's first page, as on upload.
    file = &extract(media, &1, fn _media, metadata -> [metadata: metadata] end)

    cond do
      path = opts[:source] -> file.(path)
      original_exists?(media) -> LocalSource.with_path(media, nil, file)
      # Its poster says nothing of the video.
      Media.video?(media) -> {:error, :not_found}
      true -> LocalSource.with_source(media, &extract(media, &1, fn m, d -> from_webp(m, d) end))
    end
  end

  defp extract(media, path, changes) do
    case MetadataExtractor.extract_metadata(path, media.mime_type) do
      {:ok, metadata} when map_size(metadata) > 0 ->
        changes = changes.(media, metadata)
        old = without_position(media.metadata)
        update(media, Keyword.update!(changes, :metadata, &with_exif(Map.merge(old, &1), old)))

      {:ok, _empty} ->
        {:error, :metadata_unavailable}
    end
  end

  # With the original gone, only the served WebP can be measured. It may be
  # smaller, so the recorded size of the original stays, turned if it lies on
  # its side (before 0.11). The WebP's own recorded size is corrected.
  defp from_webp(%{metadata: %{"width" => w, "height" => h}} = media, %{"width" => _} = webp) do
    turned? =
      (w > h and webp["width"] < webp["height"]) or (w < h and webp["width"] > webp["height"])

    size = if turned?, do: %{"width" => h, "height" => w}, else: %{}

    case media.custom_properties do
      %{"webp_width" => _, "webp_height" => _} = props ->
        props = %{props | "webp_width" => webp["width"], "webp_height" => webp["height"]}
        [metadata: size, custom_properties: props]

      _ ->
        [metadata: size]
    end
  end

  defp from_webp(_media, metadata), do: [metadata: metadata]

  @doc false
  # `metadata` with the EXIF `old` has and its file no longer does: the
  # original is stored without most of it (strip_original/2). None when
  # metadata isn't extracted at all.
  @spec with_exif(map(), map() | nil) :: map()
  def with_exif(metadata, _old) when metadata == %{}, do: metadata

  def with_exif(metadata, old) do
    case without_position(old) do
      %{"exif" => %{} = exif} ->
        Map.update(metadata, "exif", exif, &if(is_map(&1), do: Map.merge(exif, &1), else: &1))

      _ ->
        metadata
    end
  end

  # Extracted before 0.11, when EXIF kept the GPS position.
  defp without_position(%{"exif" => %{"gps" => _}} = metadata),
    do: Map.update!(metadata, "exif", &Map.delete(&1, "gps"))

  defp without_position(metadata), do: metadata || %{}

  @doc """
  Remove from the stored original what the collection's `strip_metadata:` says
  (see `PhxMediaLibrary.Config.strip_metadata/1`), as uploads do before they
  store it. The picture's own bytes are copied, not encoded again. There is no
  way back: the file is replaced.

  For JPEG, PNG, WebP, AVIF and HEIC; other files are skipped. When
  `keep_original: false` deleted the original, the served WebP is cleaned.
  A file whose checksum doesn't match the record's is left as it is, since the
  new checksum would hide that. A GPS position in the record's EXIF, from
  before 0.11, is removed too.

  ## Examples

      {:ok, media} = PhxMediaLibrary.Pipeline.strip_original(media)
      {:skip, :clean} = PhxMediaLibrary.Pipeline.strip_original(media)

  """
  @spec strip_original(Media.t(), keyword()) :: result()
  def strip_original(%Media{} = media, opts \\ []) do
    parts = Model.strip_metadata(target(media, opts), media.collection_name)

    cond do
      parts == [] -> {:skip, :disabled}
      not String.starts_with?(media.mime_type || "", "image/") -> {:skip, :not_image}
      original_exists?(media) -> strip_file(media, PathGenerator.relative_path(media, nil), parts)
      serves?(media, "webp") -> strip_file(media, media.custom_properties["webp"], parts)
      true -> {:error, :not_found}
    end
  end

  defp strip_file(media, path, parts) do
    storage = Config.storage_adapter(media.disk)
    original? = path == PathGenerator.relative_path(media, nil)

    type = if original?, do: media.mime_type, else: "image/webp"
    metadata = without_position(media.metadata)

    with {:ok, content} <- StorageWrapper.get(storage, path),
         :ok <- if(original?, do: intact(media, content), else: :ok),
         {:ok, stripped} <- strip_content(content, type, parts) do
      changes = [metadata: metadata] ++ if(original?, do: describe(stripped), else: [])
      save_with_file(storage, path, stripped, type, fn -> update(media, changes) end)
    else
      :unchanged when metadata != media.metadata -> update(media, metadata: metadata)
      :unchanged -> {:skip, :clean}
      {:error, :unsupported} -> {:skip, :not_supported}
      {:error, _} = error -> error
    end
  end

  # A JPEG that doesn't start like one is damaged.
  defp strip_content(content, mime_type, parts) do
    with {:error, :unsupported} <- FileMetadata.strip(content, parts),
         do: {:error, if(FileMetadata.format?(mime_type), do: :malformed, else: :unsupported)}
  end

  @doc false
  # Saves a record and replaces its file. When one fails, neither is changed,
  # so the call can be repeated; only a storage that stores the file and then
  # fails twice can leave them apart, which is logged. Storage may take longer
  # than the 15 seconds a transaction is given.
  @spec save_with_file(
          struct(),
          String.t(),
          binary(),
          String.t(),
          (-> {:ok, Media.t()} | {:error, term()})
        ) :: {:ok, Media.t()} | {:error, term()}
  def save_with_file(storage, path, content, mime_type, save) do
    repo = Config.repo()

    repo.transaction(
      fn ->
        with {:ok, media} <- save.(),
             :ok <- replace(storage, path, content, mime_type) do
          media
        else
          {:error, reason} -> repo.rollback(reason)
        end
      end,
      timeout: :infinity
    )
  end

  # Storage can fail to answer after it has stored the file.
  defp replace(storage, path, content, mime_type) do
    with {:error, _} = error <-
           StorageWrapper.put(storage, path, content, content_type: mime_type) do
      case StorageWrapper.get(storage, path) do
        {:ok, ^content} ->
          :ok

        {:ok, _old} ->
          error

        {:error, _} ->
          Logger.warning(
            "[PhxMediaLibrary] can't tell whether #{path} was replaced: the storage failed " <>
              "to store it and to read it. If it was, its size is #{byte_size(content)} and its " <>
              "SHA-256 #{Media.compute_checksum(content)}"
          )

          error
      end
    end
  end

  defp intact(%Media{checksum: sum, checksum_algorithm: algorithm}, content)
       when is_binary(sum) and is_binary(algorithm) do
    if Media.compute_checksum(content, algorithm) == sum,
      do: :ok,
      else: {:error, :checksum_mismatch}
  end

  defp intact(_media, _content), do: :ok

  @doc false
  # What the record says of an original with this content.
  @spec describe(binary()) :: keyword()
  def describe(content) do
    [
      size: byte_size(content),
      checksum: Media.compute_checksum(content),
      checksum_algorithm: "sha256"
    ]
  end

  @doc false
  # The content to store for an image file about to be stored, or `:unchanged`.
  # One that can't be followed is stored as it came: an upload doesn't fail
  # over its metadata.
  @spec stripped(Model.target(), atom() | String.t(), String.t() | nil, String.t()) ::
          {:ok, binary()} | :unchanged
  def stripped(target, collection_name, "image/" <> _ = mime_type, path) do
    with [_ | _] = parts <- Model.strip_metadata(target, collection_name),
         {:ok, content} <- File.read(path),
         {:ok, stripped} <- strip_content(content, mime_type, parts) do
      {:ok, stripped}
    else
      {:error, :malformed} ->
        Logger.warning(
          "[PhxMediaLibrary] an image for #{inspect(collection_name)} is stored with its " <>
            "metadata: its structure can't be followed"
        )

        :unchanged

      _nothing_to_remove ->
        :unchanged
    end
  end

  def stripped(_target, _collection_name, _mime_type, _path), do: :unchanged

  @doc """
  Generate the served WebP from the original, using the collection's WebP
  settings. Media that has a WebP serves it, so it is made again also when
  the collection no longer asks for one; the same goes for `avif/2`.
  An animated GIF gets none (see `animated?/2`).

  ## Examples

      {:ok, media} = PhxMediaLibrary.Pipeline.webp(media)
      {:skip, :disabled} = PhxMediaLibrary.Pipeline.webp(media_in_collection_without_webp)

  """
  @spec webp(Media.t(), keyword()) :: result()
  def webp(%Media{} = media, opts \\ []) do
    settings = Model.webp_settings(target(media, opts), media.collection_name)

    cond do
      not (Keyword.get(settings, :enabled, false) or serves?(media, "webp")) ->
        {:skip, :disabled}

      not Webp.convertible?(media.mime_type) ->
        {:skip, :not_convertible}

      animated?(media, opts) ->
        drop_still(media, "webp", opts)

      true ->
        storage = Config.storage_adapter(media.disk)
        original = PathGenerator.relative_path(media, nil)
        # From the original only: the served WebP is never re-encoded from
        # itself (spec 02, B14).
        with_original(media, opts, &Webp.encode(media, &1, settings, storage, original, opts))
    end
  end

  @doc """
  Generate the AVIF of the served file when the collection has `avif:` on.
  It has the served file's size (WebP's `max_dimension`, when WebP is on).
  Skipped, and logged once, when the image processor can't write AVIF.
  An animated GIF or WebP gets none (see `animated?/2`).

  ## Options

    * `:source`: a local copy of the original, to avoid fetching it
    * `:model`: the model, when the media's type isn't registered

  ## Examples

      {:ok, media} = PhxMediaLibrary.Pipeline.avif(media)
      {:skip, :disabled} = PhxMediaLibrary.Pipeline.avif(media_without_avif)

  """
  @spec avif(Media.t(), keyword()) :: result()
  def avif(%Media{} = media, opts \\ []) do
    target = target(media, opts)
    settings = Model.avif_settings(target, media.collection_name)

    cond do
      not (Keyword.get(settings, :enabled, false) or serves?(media, "avif")) ->
        {:skip, :disabled}

      not Avif.convertible?(media.mime_type) ->
        {:skip, :not_convertible}

      animated?(media, opts) ->
        drop_still(media, "avif", opts)

      not Avif.supported?() ->
        Avif.log_unsupported_once()
        # An AVIF it has stays as it is, which a rebuild should report.
        if serves?(media, "avif"), do: {:error, :avif_unsupported}, else: {:skip, :unsupported}

      true ->
        encode_avif(media, target, settings, opts)
    end
  end

  defp encode_avif(media, target, settings, opts) do
    webp = Model.webp_settings(target, media.collection_name)
    max_dimension = if webp[:enabled] or serves?(media, "webp"), do: webp[:max_dimension]
    settings = Keyword.put(settings, :max_dimension, max_dimension)
    storage = Config.storage_adapter(media.disk)
    original = PathGenerator.relative_path(media, nil)
    with_source(media, opts, &Avif.encode(media, &1, settings, storage, original, opts))
  end

  # A copy the record has is served and made again, also when the collection
  # no longer asks for one.
  defp serves?(media, format), do: is_binary((media.custom_properties || %{})[format])

  @doc """
  Whether the media is an animated GIF or WebP. It is served as uploaded: a
  WebP, AVIF or variant made of it would be a still picture in its place.
  Conversions and placeholders show its first frame.

  Read from the metadata, or from the file for media without it.

  ## Examples

      PhxMediaLibrary.Pipeline.animated?(media)
      #=> false

  """
  @spec animated?(Media.t(), keyword()) :: boolean()
  def animated?(media, opts \\ []), do: read_animated(media, opts) == true

  # true, false, :unknown when the image processor can't tell, or the error
  # reading the file gave.
  defp read_animated(%Media{metadata: %{"animated" => animated?}}, _opts), do: animated? == true

  defp read_animated(%Media{mime_type: mime} = media, opts)
       when mime in ["image/gif", "image/webp"] do
    processor = Config.image_processor()
    Code.ensure_loaded(processor)

    open = fn path ->
      with {:ok, image} <- processor.open(path), do: processor.animated?(image)
    end

    if function_exported?(processor, :animated?, 1),
      do: with_source(media, opts, open),
      else: :unknown
  end

  defp read_animated(%Media{}, _opts), do: false

  # A still copy made before 0.11 goes, so the animation is served again. Not
  # when it is the only copy left.
  defp drop_still(media, format, opts) do
    props = media.custom_properties || %{}

    if is_binary(props[format]) and original_exists?(media) do
      props = Map.drop(props, [format, "#{format}_width", "#{format}_height"])
      replace(media, [custom_properties: props], opts)
    else
      {:skip, :animated}
    end
  end

  @doc false
  # Whether webp/2, avif/2, responsive/2 or blurhash/2 makes anything from an
  # original of this type. AVIF the processor can't write doesn't count, and
  # is logged as avif/2 does.
  @spec copies_original?(Model.target(), String.t() | nil, atom() | String.t()) :: boolean()
  def copies_original?(target, mime_type, collection_name) do
    on? = &(Keyword.get(&1, :enabled, false) == true)

    String.starts_with?(mime_type || "", "image/") and
      PhxMediaLibrary.ImageProcessor.available?() and
      ((Webp.convertible?(mime_type) and on?.(Model.webp_settings(target, collection_name))) or
         (Avif.convertible?(mime_type) and avif_on?(target, collection_name)) or
         Model.responsive?(target, collection_name) or
         Config.blurhash_enabled?())
  end

  defp avif_on?(target, collection_name) do
    on? = Keyword.get(Model.avif_settings(target, collection_name), :enabled, false) == true
    if on? and not Avif.supported?(), do: Avif.log_unsupported_once()
    on? and Avif.supported?()
  end

  @doc """
  Make the placeholder images show while they load, as the collection's
  `placeholder:` says: `:blur` (a 32px WebP without metadata, or the
  collection's `size:`, on its longest side) or `:color`
  (the average color). Stored in `responsive_images` under
  `"placeholder"`, beside any variants.

  Conversions with the original's shape get none of their own: the
  original's fits them. Images with transparency get none either, as it
  would show through once they load; `%{"none" => "transparent"}` records
  that.

  ## Options

    * `:of`: the original (`nil`) and/or conversion names; default the
      original and every generated conversion
    * `:source`: a local copy of the original, to avoid fetching it
    * `:images`: local images to read instead of the stored files, by
      conversion name (a string), or `nil` for the original
    * `:model`: the model, when the media's type isn't registered

  ## Examples

      {:ok, media} = PhxMediaLibrary.Pipeline.placeholder(media)
      {:skip, :disabled} = PhxMediaLibrary.Pipeline.placeholder(media_in_a_collection_without)

  """
  @spec placeholder(Media.t(), keyword()) :: result()
  def placeholder(%Media{} = media, opts \\ []) do
    kind = Model.placeholder(target(media, opts), media.collection_name)
    size = Model.placeholder_size(target(media, opts), media.collection_name)
    of = Keyword.get(opts, :of, [nil | Map.keys(media.generated_conversions || %{})])

    cond do
      kind == false ->
        {:skip, :disabled}

      not Media.image_source?(media) ->
        {:skip, :not_image}

      true ->
        placeholders =
          for source <- of,
              {:ok, placeholder} <-
                [logged(make_placeholder(media, source, {kind, size}, opts), media)],
              into: %{},
              do: {responsive_key(source), placeholder}

        if placeholders == %{},
          do: {:skip, :no_placeholder},
          else: update(media, [responsive_images: put_placeholders(media, placeholders)], opts)
    end
  end

  # A failed placeholder never fails the upload or job, but is logged.
  defp logged({:error, reason} = error, media) do
    Logger.warning(
      "[PhxMediaLibrary] placeholder failed for media #{inspect(media.id)}: #{inspect(reason)}"
    )

    error
  end

  defp logged(result, _media), do: result

  defp make_placeholder(media, source, kind, opts) do
    # Conversions are compared with the original's shape; it isn't.
    fun = &placeholder_from(&1, kind, source && media)

    case local_image(opts, source) do
      nil when is_nil(source) -> with_source(media, opts, fun)
      nil -> LocalSource.with_path(media, source, fun)
      path -> fun.(path)
    end
  end

  defp local_image(opts, source),
    do: opts |> Keyword.get(:images, %{}) |> Map.get(source && to_string(source))

  # `media` is given for conversions: same-shape ones are skipped.
  defp placeholder_from(path, kind, media) do
    processor = Config.image_processor()

    with {:ok, image} <- processor.open(path),
         :ok <- own_shape(image, media, processor) do
      # A placeholder would show through the transparent parts once the
      # image has loaded. Recorded, so the doctor doesn't ask for one.
      if alpha?(image, processor),
        do: {:ok, %{"none" => "transparent"}},
        else: tiny_or_color(image, kind, processor)
    end
  end

  defp alpha?(image, processor) do
    Code.ensure_loaded(processor)
    function_exported?(processor, :has_alpha?, 1) and processor.has_alpha?(image)
  end

  defp own_shape(_image, nil, _processor), do: :ok

  defp own_shape(image, media, processor) do
    with {:ok, {width, height}} <- processor.dimensions(image) do
      case Media.dimensions(media, nil) do
        {ow, oh} when ow > 0 and abs(round(width * oh / ow) - height) <= 1 -> {:skip, :same_shape}
        _ -> :ok
      end
    end
  end

  defp tiny_or_color(image, {:blur, size}, processor) do
    Code.ensure_loaded(processor)

    result =
      if function_exported?(processor, :tiny_placeholder, 2),
        do: processor.tiny_placeholder(image, size),
        else: processor.tiny_placeholder(image)

    with {:ok, tiny} <- result do
      {:ok, %{"data_uri" => tiny.data_uri, "width" => tiny.width, "height" => tiny.height}}
    end
  end

  defp tiny_or_color(image, {:color, _size}, processor) do
    Code.ensure_loaded(processor)

    if function_exported?(processor, :average_color, 1) do
      with {:ok, color} <- processor.average_color(image), do: {:ok, %{"color" => color}}
    else
      {:skip, :not_supported}
    end
  end

  defp put_placeholders(media, placeholders) do
    Enum.reduce(placeholders, media.responsive_images || %{}, fn {key, placeholder}, acc ->
      entry =
        case Map.get(acc, key) do
          %{} = entry -> entry
          # Legacy shape: a bare list of variants.
          variants when is_list(variants) -> %{"variants" => variants}
          nil -> %{}
        end

      Map.put(acc, key, Map.put(entry, "placeholder", placeholder))
    end)
  end

  defp responsive_key(nil), do: "original"
  defp responsive_key(conversion), do: to_string(conversion)

  @doc """
  Store a frame of a video as its poster, which `PhxMediaLibrary.poster_url/2`
  gives the URL of and its conversions and placeholder are made from (see
  `conversions/2` and `placeholder/2`, which don't run here).

  The frame is at a tenth of the video, at most 5 seconds in. It needs a video
  processor, FFmpeg by default (see `PhxMediaLibrary.VideoProcessor`).

  ## Options

    * `:source`: a local copy of the video, to avoid fetching it
    * `:write`: `false` to return the change instead of saving it

  ## Examples

      {:ok, media} = PhxMediaLibrary.Pipeline.poster(media)
      {:skip, :not_video} = PhxMediaLibrary.Pipeline.poster(photo)

  """
  @spec poster(Media.t(), keyword()) :: result()
  def poster(%Media{} = media, opts \\ []) do
    processor = Config.video_processor()

    cond do
      not Media.video?(media) ->
        {:skip, :not_video}

      not processor.available?() ->
        {:skip, :no_video_processor}

      true ->
        extract = &processor.extract_poster(&1, poster_offset(media))

        result =
          case opts[:source] do
            nil -> LocalSource.with_path(media, nil, extract)
            path -> extract.(path)
          end

        with {:ok, jpeg} <- result, do: store_poster(media, jpeg, opts)
    end
  end

  defp poster_offset(media) do
    duration =
      case (media.metadata || %{})["duration"] do
        seconds when is_number(seconds) -> seconds
        text when is_binary(text) -> with({seconds, _} <- Float.parse(text), do: seconds)
        _ -> 0.0
      end

    if is_number(duration), do: min(duration * 0.1, 5.0) |> max(0.0), else: 0.0
  end

  # Its URL is made when it is shown (UrlGenerator.poster_url/2).
  defp store_poster(media, jpeg, opts) do
    path = media |> PathGenerator.relative_path(nil) |> Path.dirname() |> Path.join("poster.jpg")

    with :ok <- media.disk |> Config.storage_adapter() |> StorageWrapper.put(path, jpeg) do
      images = media.responsive_images || %{}

      # A conversion called :poster has its sizes there too.
      entry = Map.merge(images["poster"] || %{}, %{"path" => path}) |> Map.delete("url")
      replace(media, [responsive_images: Map.put(images, "poster", entry)], opts)
    end
  end

  @doc """
  Make the image's BlurHash and store it in `responsive_images["blurhash"]`,
  when `responsive_images: [blurhash: true]` is set and the `:image` library
  is available. A failed hash never fails an upload or job.

  ## Options

    * `:source`: a local file to read instead of the stored original
    * `:write`: `false` to return the change instead of saving it

  ## Examples

      {:ok, media} = PhxMediaLibrary.Pipeline.blurhash(media)
      media.responsive_images["blurhash"]
      #=> "LKO2?V%2Tw=w]~RBVZRi};RPxuwH"

  """
  @spec blurhash(Media.t(), keyword()) :: result()
  def blurhash(%Media{} = media, opts \\ []) do
    cond do
      not Config.blurhash_enabled?() ->
        {:skip, :disabled}

      not String.starts_with?(media.mime_type || "", "image/") ->
        {:skip, :not_image}

      true ->
        with {:ok, hash} <- with_source(media, opts, &PhxMediaLibrary.Blurhash.generate/1) do
          update(
            media,
            [responsive_images: Map.put(media.responsive_images || %{}, "blurhash", hash)],
            opts
          )
        end
    end
  end

  @doc """
  Generate responsive variants with the collection's widths, and store them
  alongside what `responsive_images` already holds (blurhash, poster, ...).

  Variants of the original are made only for collections that opt in (see
  `PhxMediaLibrary.Model.responsive?/3`); variants of conversions follow
  `PhxMediaLibrary.Model.conversion_responsive?/2`. A failure for the
  original fails the step; a failure for a conversion is logged. Variants the
  media already has are served, so they are always made again.
  An animated original gets none (see `animated?/2`), its conversions do.

  ## Options

    * `:of`: what to generate variants of: `nil` for the original and/or
      conversion names. Default `[nil]`.
    * `:requested`: `true` when the caller asked for responsive images
      explicitly (`with_responsive_images/1`), even if the collection
      doesn't opt in
    * `:source`: a local copy of the original, to avoid fetching it
    * `:images`: local images to read instead of the stored files, by
      conversion name (a string)

  ## Examples

      {:ok, media} = PhxMediaLibrary.Pipeline.responsive(media, of: [nil, :thumb])

  """
  @spec responsive(Media.t(), keyword()) :: result()
  def responsive(%Media{} = media, opts \\ []) do
    target = target(media, opts)

    requested? = Keyword.get(opts, :requested, false)

    sources =
      Enum.filter(
        Keyword.get(opts, :of, [nil]),
        &(ResponsiveImages.formats(media, &1) != [] or
            responsive_for?(target, media, &1, requested?))
      )

    cond do
      sources == [] ->
        {:skip, :disabled}

      nil in sources and animated?(media, opts) ->
        # Still variants made before 0.11 go with it.
        still = without_variants(media)

        if sources == [nil] and still == media,
          do: {:skip, :animated},
          else: store_variants(media, still, sources -- [nil], opts)

      true ->
        store_variants(media, media, sources, opts)
    end
  end

  # `base` is `media` with the entries the new ones are added to.
  defp store_variants(media, base, sources, opts) do
    widths = Model.responsive_settings(target(media, opts), media.collection_name)[:widths]

    with {:ok, data} <- generate_variants(base, sources, widths, opts) do
      responsive = merge_responsive(base.responsive_images || %{}, data)
      replace(media, [responsive_images: responsive], opts)
    end
  end

  # Without the original's variants; its placeholder stays.
  defp without_variants(%Media{responsive_images: %{"original" => %{} = entry}} = media) do
    entry = Map.drop(entry, ["variants", "widths", "width", "height", "formats"])
    put_in(media.responsive_images["original"], entry)
  end

  # Before 0.8: a bare list of variants.
  defp without_variants(%Media{responsive_images: %{"original" => [_ | _]} = images} = media),
    do: %{media | responsive_images: Map.delete(images, "original")}

  defp without_variants(media), do: media

  # The original's variants need a full-size image to end its srcset: a
  # PDF's conversions get variants, the PDF itself doesn't.
  defp responsive_for?(target, media, nil, requested?),
    do:
      String.starts_with?(media.mime_type || "", "image/") and
        Model.responsive?(target, media.collection_name, requested?)

  defp responsive_for?(target, media, _conversion, _requested?),
    do: Model.conversion_responsive?(target, media.collection_name)

  # New variants replace old ones, of either shape; other keys of an entry
  # (its placeholder) stay.
  defp merge_responsive(existing, data) do
    Map.merge(existing, data, fn
      _key, %{} = old, %{} = new -> old |> Map.drop(["variants", "reuses"]) |> Map.merge(new)
      _key, _old, new -> new
    end)
  end

  # Conversions see the original's data generated before them, so they can
  # reuse its variants (ADR-024).
  defp generate_variants(media, sources, widths, opts) do
    Enum.reduce_while(sources, {:ok, %{}}, fn source, {:ok, acc} ->
      media_so_far = %{media | responsive_images: Map.merge(media.responsive_images || %{}, acc)}

      local = if source, do: local_image(opts, source), else: opts[:source]

      case {source,
            ResponsiveImages.generate(media_so_far, source, widths: widths, source: local)} do
        {_, {:ok, data}} -> {:cont, {:ok, Map.merge(acc, data)}}
        {nil, {:error, _} = error} -> {:halt, error}
        {_conversion, {:error, _} = error} -> {:cont, {:ok, keep(acc, error, media, source)}}
      end
    end)
  end

  defp keep(acc, {:error, reason}, media, conversion) do
    Logger.warning(
      "[PhxMediaLibrary] variants of #{conversion} failed for media #{inspect(media.id)}: " <>
        inspect(reason)
    )

    acc
  end

  @doc """
  Run the collection's conversions synchronously.

  ## Options

    * `:only`: conversion names to run (atoms or strings); default all

  ## Examples

      :ok = PhxMediaLibrary.Pipeline.conversions(media, only: [:thumb])

  """
  @spec conversions(Media.t(), keyword()) :: :ok | {:skip, atom()} | {:error, term()}
  def conversions(%Media{} = media, opts \\ []) do
    only = opts |> Keyword.get(:only, []) |> Enum.map(&to_string/1)

    target(media, opts)
    |> Model.conversions(media.collection_name)
    |> Enum.filter(&(only == [] or to_string(&1.name) in only))
    |> case do
      [] -> {:skip, :no_conversions}
      conversions -> Conversions.process(media, conversions)
    end
  end

  @doc """
  Delete the original of media that serves a WebP, when the collection says
  `keep_original: false`. The record is unchanged. An animated original stays
  (see `animated?/2`), as does a GIF when the image processor can't tell.

  ## Options

    * `:dry_run`: report what would happen without deleting

  ## Examples

      :ok = PhxMediaLibrary.Pipeline.drop_original(media)
      {:skip, :keep_original} = PhxMediaLibrary.Pipeline.drop_original(media_keeping_originals)

  """
  @spec drop_original(Media.t(), keyword()) :: :ok | {:skip, atom()} | {:error, term()}
  def drop_original(%Media{} = media, opts \\ []) do
    settings = Model.webp_settings(target(media, opts), media.collection_name)

    cond do
      Keyword.get(settings, :keep_original, true) -> {:skip, :keep_original}
      not webp_served?(media) -> {:skip, :no_webp}
      not original_exists?(media) -> {:skip, :already_gone}
      true -> drop(media, read_animated(media, []), opts)
    end
  end

  defp original_exists?(media) do
    media.disk
    |> Config.storage_adapter()
    |> StorageWrapper.exists?(PathGenerator.relative_path(media, nil))
  end

  # The WebP of an animated image is a still copy from before 0.11.
  defp drop(_media, true = _animated?, _opts), do: {:skip, :animated}

  defp drop(media, false, opts) do
    if Keyword.get(opts, :dry_run, false) do
      :ok
    else
      case Webp.drop_original(media) do
        # The WebP *is* the original path; nothing to drop.
        :skip -> {:skip, :no_webp}
        result -> result
      end
    end
  end

  # Not known to be still, so not deleted.
  defp drop(_media, :unknown, _opts), do: {:skip, :maybe_animated}
  defp drop(_media, {:error, _} = error, _opts), do: error

  @doc """
  Move all of the media's files to the name its collection's `file_naming`
  gives (see `PhxMediaLibrary.FileName`), for media stored before file
  naming or under another strategy.

  Every file the media owns is copied to its new path: the original,
  conversions, WebP and responsive variants. Then the record is updated,
  and only after that are the old files deleted, so an interrupted run can
  simply be repeated. Files already missing are skipped. Media without
  `metadata["original_file_name"]` gets it from its current name, so alt
  text keeps working.

  URLs change: pages or caches holding the old URLs will 404.

  ## Examples

      {:ok, media} = PhxMediaLibrary.Pipeline.rename(media)
      {:skip, :already_named} = PhxMediaLibrary.Pipeline.rename(media)

  """
  @spec rename(Media.t(), keyword()) :: result()
  def rename(%Media{} = media, opts \\ []) do
    strategy = Model.file_naming(target(media, opts), media.collection_name)

    if named?(media, strategy) do
      {:skip, :already_named}
    else
      move_files(media, FileName.storage_name(strategy, upload_info(media)))
    end
  end

  @doc """
  Whether the media's stored name follows its collection's `file_naming`.

  ## Examples

      PhxMediaLibrary.Pipeline.named?(media, :semantic)
      #=> true

  """
  @spec named?(Media.t(), FileName.strategy()) :: boolean()
  def named?(%Media{file_name: file_name}, :random), do: FileName.random_name?(file_name)

  def named?(%Media{} = media, strategy),
    do: media.file_name == FileName.storage_name(strategy, upload_info(media))

  defp upload_info(media) do
    %{
      original: Media.original_file_name(media),
      mime_type: media.mime_type,
      mediable_type: media.mediable_type,
      mediable_id: media.mediable_id,
      collection_name: media.collection_name,
      uuid: media.uuid
    }
  end

  defp move_files(media, new_name) do
    renamed = %{media | file_name: new_name}
    moves = path_moves(media, renamed)
    files = Enum.filter(Media.owned_files(media), fn {_disk, path} -> moves[path] end)

    with :ok <- copy_files(files, moves, media),
         {:ok, updated} <-
           update(media,
             file_name: new_name,
             custom_properties: rewrite_paths(media.custom_properties || %{}, moves),
             responsive_images: rewrite_paths(media.responsive_images || %{}, moves),
             metadata:
               Map.put_new(
                 media.metadata || %{},
                 "original_file_name",
                 Media.original_file_name(media)
               )
           ) do
      Media.delete_stored(files)
      {:ok, updated}
    end
  end

  # Old path => new path for every file the media owns. Conversions and the
  # WebP are named by the path generator; responsive variants are
  # "{name}_..." beside them; anything else (the video poster) keeps its name.
  defp path_moves(media, renamed) do
    conversions =
      for name <- Map.keys(media.generated_conversions || %{}),
          move <-
            Enum.zip(
              PathGenerator.conversion_paths(media, name),
              PathGenerator.conversion_paths(renamed, name)
            ),
          do: move

    named =
      [{PathGenerator.relative_path(media, nil), PathGenerator.relative_path(renamed, nil)}]
      |> Kernel.++(conversions)
      |> Map.new()
      |> put_sibling_move(media, renamed, "webp")
      |> put_sibling_move(media, renamed, "avif")

    old_name = Path.rootname(media.file_name)
    new_name = Path.rootname(renamed.file_name)

    media
    |> Media.owned_paths()
    |> Map.new(fn path ->
      {path, Map.get_lazy(named, path, fn -> rename_variant(path, old_name, new_name) end)}
    end)
    |> Map.reject(fn {old, new} -> old == new end)
  end

  # The WebP or AVIF beside the original moves with it.
  defp put_sibling_move(moves, media, renamed, format) do
    case (media.custom_properties || %{})[format] do
      path when is_binary(path) ->
        new_path = Path.rootname(PathGenerator.relative_path(renamed, nil)) <> "." <> format
        Map.put(moves, path, new_path)

      _ ->
        moves
    end
  end

  defp rename_variant(path, old_name, new_name) do
    base = Path.basename(path)

    if String.starts_with?(base, old_name <> "_") do
      Path.join(Path.dirname(path), new_name <> String.replace_prefix(base, old_name, ""))
    else
      path
    end
  end

  defp copy_files(files, moves, media) do
    original = PathGenerator.relative_path(media, nil)

    Enum.reduce_while(files, :ok, fn {disk, old}, :ok ->
      storage = Config.storage_adapter(disk)
      type = if old == original, do: [content_type: media.mime_type], else: []

      case copy_file(storage, old, storage, moves[old], type) do
        {:error, _} = error -> {:halt, error}
        _copied_or_missing -> {:cont, :ok}
      end
    end)
  end

  defp copy_file(from, old, to, new, opts) do
    case read(from, old) do
      {:ok, content} -> StorageWrapper.put(to, new, content, opts)
      missing_or_error -> missing_or_error
    end
  end

  # Not exists?/2, which is false on S3 for an error too: a file that can't be
  # read now would be left behind.
  defp read(storage, path) do
    case StorageWrapper.get(storage, path) do
      {:error, reason} when reason in [:not_found, :enoent] -> :missing
      {:error, {:http_error, 404, _}} -> :missing
      content_or_error -> content_or_error
    end
  end

  @doc """
  Move the media's conversions and their responsive sizes to the disk now set
  for them (`conversions_disk:` on the collection or in the config, else the
  media's own), for media stored before the setting changed. The files are
  copied as they are, then the record is updated, and only after that are the
  old files deleted. After an error the record still names the old disk and all
  files are there; the next run copies them again.

  First a small file is written to the new disk and looked for on the old one.
  When it is there, the two are names for the same place, and only the record
  changes.

  Their URLs change. The disk given for one upload (`conversions_disk:` in
  `to_collection/3`) isn't the collection's, so its conversions move too. Those
  of a model or collection that no longer exists stay where they are.

  ## Examples

      {:ok, media} = PhxMediaLibrary.Pipeline.move_conversions(media)
      {:skip, :same_disk} = PhxMediaLibrary.Pipeline.move_conversions(media)

  """
  @spec move_conversions(Media.t(), keyword()) :: result()
  def move_conversions(%Media{} = media, opts \\ []) do
    # The row as it is now: a job may have made more since `media` was read.
    with true <- moves_conversions?(media, opts),
         %Media{} = media <- Config.repo().reload(media),
         true <- moves_conversions?(media, opts) do
      move_conversions(media, Media.conversions_disk(media), disk_set(media, opts), opts)
    else
      false -> {:skip, :same_disk}
      nil -> {:error, :not_found}
    end
  end

  defp move_conversions(media, from, to, opts) do
    paths = conversion_paths(media, from, to)
    {old, new} = storages = {Config.storage_adapter(from), Config.storage_adapter(to)}

    with {:ok, same?} <- same_place(paths, storages),
         :ok <- if(same?, do: :ok, else: copy_all(paths, old, new)),
         {:ok, now} <- record_disk(media, to),
         {:recorded?, true, _now} <- {:recorded?, Media.conversions_disk(now) == "#{to}", now} do
      unless same?, do: StorageWrapper.delete_many(old, paths)
      own_variants(now, opts)
    else
      # Changed since it was read, by a job that ended or a rename: once more.
      {:recorded?, false, now} -> move_conversions(now, opts)
      error -> error
    end
  rescue
    # Deleted since it was read, with the files its record named.
    Ecto.StaleEntryError ->
      delete_copies(media, from, to)
      {:error, :not_found}
  end

  defp delete_copies(media, from, to),
    do:
      to
      |> Config.storage_adapter()
      |> StorageWrapper.delete_many(conversion_paths(media, from, to))

  @doc false
  # Whether another disk than the one they are on is now set for them.
  @spec moves_conversions?(Media.t(), keyword()) :: boolean()
  def moves_conversions?(media, opts \\ []) do
    Model.collection(target(media, opts), media.collection_name) != nil and
      to_string(disk_set(media, opts)) != Media.conversions_disk(media)
  end

  defp disk_set(media, opts),
    do: Model.conversions_disk(target(media, opts), media.collection_name) || media.disk

  @doc false
  # Deletes the conversions a job made on `disk` while they were moved away from
  # it, unless they have been moved back.
  @spec delete_left_behind(Media.t(), String.t()) :: :ok
  def delete_left_behind(media, disk) do
    now = Media.conversions_disk(media)
    paths = conversion_paths(media, disk, now)
    {old, _new} = storages = {Config.storage_adapter(disk), Config.storage_adapter(now)}

    with {:ok, false} <- same_place(paths, storages),
         %Media{} = row <- Config.repo().reload(media),
         true <- Media.conversions_disk(row) == now,
         do: StorageWrapper.delete_many(old, paths)

    :ok
  end

  # The files that are on another disk when the conversions are.
  defp conversion_paths(media, from, to) do
    [at_from, at_to] = for disk <- [from, to], do: Media.owned_files(on_disk(media, disk))
    for {_disk, path} <- at_to -- at_from, do: path
  end

  defp on_disk(media, disk) do
    properties = Media.put_conversions_disk(media.custom_properties || %{}, disk, media.disk)
    %{media | custom_properties: properties}
  end

  # Only while the row is as it was when its files were copied.
  defp record_disk(media, disk) do
    Media.update_row(media, fn row ->
      if files(row) == files(media),
        do: %{custom_properties: on_disk(row, disk).custom_properties},
        else: %{}
    end)
  end

  # What changes with the files: their names, and when they were made.
  defp files(media) do
    {Media.owned_files(media), media.processing_finished_at, media.processing_failed_at,
     (media.custom_properties || %{})["cropped_at"]}
  end

  # Two disks can be one bucket or directory: deleting the old files would then
  # delete the new ones.
  defp same_place([], _storages), do: {:ok, false}

  defp same_place([path | _] = paths, {old, new}) do
    marker = path |> Path.dirname() |> Path.join("move-#{Ecto.UUID.generate()}.txt")

    found =
      with :ok <- StorageWrapper.put(new, marker, "Is this disk the same as the other?"),
           do: {:found, read(old, marker)}

    StorageWrapper.delete(new, marker)

    case found do
      {:found, {:ok, _content}} -> {:ok, true}
      {:found, :missing} -> {:ok, false}
      {:found, {:error, {:http_error, 403, _}} = error} -> missing_if_readable(old, paths, error)
      {:found, error} -> error
      error -> error
    end
  end

  # S3 answers 403 for a missing file without the right to list the bucket. It
  # does so for every file when the keys are wrong.
  defp missing_if_readable(old, paths, error) do
    if Enum.any?(paths, &match?({:ok, _}, read(old, &1))), do: {:ok, false}, else: error
  end

  # Files that are gone are left out: the doctor reports them. When all are, it
  # is more likely the disk that can't be reached.
  defp copy_all([], _old, _new), do: :ok

  defp copy_all(paths, old, new) do
    Enum.reduce_while(paths, {:error, :not_found}, fn path, result ->
      case copy_file(old, path, new, path, []) do
        :ok -> {:cont, :ok}
        :missing -> {:cont, result}
        error -> {:halt, error}
      end
    end)
  end

  # Conversions that shared the original's variants can't from another disk.
  defp own_variants(media, opts) do
    sharing =
      for {name, %{"reuses" => _}} <- media.responsive_images || %{},
          Media.conversions_disk(media) != media.disk,
          do: name

    if sharing == [], do: {:ok, media}, else: responsive(media, [of: sharing] ++ opts)
  end

  # Replace stored paths ("path" entries and the WebP) after a move.
  defp rewrite_paths(map, moves) when is_map(map) do
    Map.new(map, fn
      {key, path} when key in ["path", "webp", "avif"] and is_binary(path) ->
        {key, Map.get(moves, path, path)}

      {key, value} ->
        {key, rewrite_paths(value, moves)}
    end)
  end

  defp rewrite_paths(list, moves) when is_list(list),
    do: Enum.map(list, &rewrite_paths(&1, moves))

  defp rewrite_paths(value, _moves), do: value

  @doc """
  Whether the media serves a WebP derivative.

  ## Examples

      PhxMediaLibrary.Pipeline.webp_served?(media)
      #=> true

  """
  @spec webp_served?(Media.t()) :: boolean()
  def webp_served?(%Media{custom_properties: %{"webp" => webp}}) when is_binary(webp), do: true
  def webp_served?(%Media{}), do: false

  defp target(media, opts), do: Keyword.get(opts, :model) || media

  # The original as an image (a PDF's first page), from the upload's file
  # or from storage.
  # The upload's file when the step is given one, else the stored source:
  # the original, or the served WebP when keep_original: false deleted it.
  defp with_source(media, opts, fun) do
    case Keyword.fetch(opts, :source) do
      {:ok, path} -> LocalSource.as_image(path, media.mime_type, fun)
      :error -> LocalSource.with_source(media, fun)
    end
  end

  defp with_original(media, opts, fun) do
    case Keyword.fetch(opts, :source) do
      {:ok, path} -> LocalSource.as_image(path, media.mime_type, fun)
      :error -> LocalSource.with_image(media, fun)
    end
  end

  # Updates the media and deletes the files it then no longer owns. A record
  # not written yet still owns them.
  defp replace(media, changes, opts) do
    with {:ok, updated} <- update(media, changes, opts) do
      if Keyword.get(opts, :write, true), do: Media.delete_replaced_files(media, updated)
      {:ok, updated}
    end
  end

  defp update(media, changes, opts \\ []),
    do: Media.save_changes(media, changes, write: Keyword.get(opts, :write, true))
end
