defmodule PhxMediaLibrary.Media do
  @moduledoc """
  The Media schema represents a file associated with an Ecto model.

      media = PhxMediaLibrary.get_first_media(post, :images)
      media.file_name                        #=> "posts_42_images_<uuid>.jpg"
      media.metadata["original_file_name"]   #=> "Summer dress.jpg"
      PhxMediaLibrary.url(media, :thumb)     #=> "/uploads/posts/42/<uuid>/posts_42_images_<uuid>_thumb.jpg"

  ## Fields

  - `uuid` - Unique identifier used in file paths
  - `collection_name` - The collection this media belongs to
  - `name` - The uploaded name as a slug, without extension
  - `file_name` - The stored filename, chosen by the library (see
    `PhxMediaLibrary.FileName`); the uploaded name is in
    `metadata["original_file_name"]`
  - `mime_type` - MIME type of the file
  - `disk` - Storage disk name (e.g., "local", "s3")
  - `size` - File size in bytes
  - `custom_properties` - User-defined metadata
  - `generated_conversions` - Map of generated conversion names to `true`,
    or to the file extension of a conversion stored in another format than
    the original (e.g. `"thumb" => "webp"`)
  - `responsive_images` - Data for responsive image srcset
  - `mediable_type` - The type of the associated model (e.g., "posts")
  - `mediable_id` - The ID of the associated model
  - `order_column` - For ordering media within a collection
  - `checksum` - SHA-256 (or other algorithm) hash of the file contents
  - `checksum_algorithm` - Algorithm used for the checksum (e.g., "sha256")
  - `metadata` - Automatically extracted file metadata (dimensions, duration, EXIF, etc.)
  - `processing_started_at`, `processing_finished_at`,
    `processing_failed_at`, `processing_error` - the state of its
    background work (see `processing_status/1`)

  """

  use Ecto.Schema
  import Ecto.Changeset
  import Ecto.Query

  alias PhxMediaLibrary.{
    Config,
    Conversion,
    DocumentRenderer,
    Model,
    PathGenerator,
    ResponsiveImages,
    StorageWrapper,
    Telemetry,
    UrlGenerator
  }

  @type t :: %__MODULE__{}

  # Columns whose keys have different writers (save_changes/3).
  @maps [:custom_properties, :metadata, :generated_conversions, :responsive_images]

  @mediable_id_type Application.compile_env(:phx_media_library, :mediable_id_type, :binary_id)

  # Time-ordered ids (UUIDv7): new rows land at the end of the index.
  @primary_key {:id, PhxMediaLibrary.UUIDv7, autogenerate: true}
  @foreign_key_type :binary_id
  schema "media" do
    field(:uuid, :string)
    field(:collection_name, :string, default: "default")
    field(:name, :string)
    field(:file_name, :string)
    field(:mime_type, :string)
    field(:disk, :string)
    field(:size, :integer)
    field(:custom_properties, :map, default: %{})
    field(:generated_conversions, :map, default: %{})
    field(:responsive_images, :map, default: %{})
    field(:order_column, :integer)
    field(:checksum, :string)
    field(:checksum_algorithm, :string, default: "sha256")
    field(:metadata, :map, default: %{})
    field(:deleted_at, :utc_datetime)
    field(:processing_started_at, :utc_datetime)
    field(:processing_finished_at, :utc_datetime)
    field(:processing_failed_at, :utc_datetime)
    field(:processing_error, :string)

    # Polymorphic association
    field(:mediable_type, :string)
    field(:mediable_id, @mediable_id_type)

    timestamps(type: :utc_datetime)
  end

  @required_fields ~w(uuid collection_name name file_name mime_type disk size mediable_type mediable_id)a
  @optional_fields ~w(custom_properties generated_conversions responsive_images order_column checksum checksum_algorithm metadata deleted_at processing_started_at processing_finished_at processing_failed_at processing_error)a

  @doc false
  def changeset(media, attrs) do
    media
    |> cast(attrs, @required_fields ++ @optional_fields)
    |> validate_required(@required_fields)
    |> unique_constraint(:uuid)
  end

  @doc """
  Query media for a given model, optionally filtered by collection.

  By default, soft-deleted records are excluded when soft deletes are
  enabled. Pass `include_trashed: true` to include them.
  """
  @spec for_model(Ecto.Schema.t(), atom() | nil) :: [t()]
  def for_model(model, collection_name \\ nil) do
    model
    |> for_model_query(collection_name)
    |> order_by([m], asc: m.order_column, asc: m.inserted_at)
    |> Config.repo().all()
  end

  defp for_model_query(model, collection_name) do
    mediable_type = PhxMediaLibrary.Model.mediable_type(model)
    mediable_id = model.id

    query =
      from(m in __MODULE__,
        where: m.mediable_type == ^mediable_type,
        where: m.mediable_id == ^mediable_id
      )

    query =
      if collection_name do
        where(query, [m], m.collection_name == ^to_string(collection_name))
      else
        query
      end

    exclude_trashed(query)
  end

  @doc """
  Get one media item by `id`, only if it belongs to `model` (and to
  `collection_name`, unless that is `nil`). Returns `nil` otherwise, or when
  `id` isn't a valid ID.

  Use this when the ID comes from a client (a LiveView event, a form), so a
  user can't reach media attached to another record by changing the ID.
  Whether the user may edit `model` at all is for your app to decide.

  ## Examples

      Media.get_for_model(post, :images, id)
      #=> %Media{} | nil

  """
  @spec get_for_model(Ecto.Schema.t(), atom() | String.t() | nil, term()) :: t() | nil
  def get_for_model(model, collection_name, id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        model
        |> for_model_query(collection_name)
        |> where([m], m.id == ^id)
        |> Config.repo().one()

      :error ->
        nil
    end
  end

  @doc """
  Get the URL for this media item.

  Pass `opts` to forward adapter-specific options such as `signed: true`,
  `download: true`, or `cache_bust: true`. See `PhxMediaLibrary.UrlGenerator`
  for the full list.

  `width: 320` returns the URL of the smallest responsive variant at least that
  wide (the widest one when none is), so a thumbnail slot never downloads the
  full-size file. Media without responsive variants return their regular URL.

      Media.url(media, nil, width: 320)
      # => "/uploads/products/1/uuid/responsive/photo_320w.webp"
  """
  @spec url(t(), atom() | nil, keyword()) :: String.t()
  def url(%__MODULE__{} = media, conversion \\ nil, opts \\ []) do
    UrlGenerator.url(media, conversion, opts)
  end

  @doc """
  Get a CDN-friendly URL with a cache-busting fingerprint query parameter.

  Appends `?vsn={checksum[0..7]}` when the media item has a stored checksum,
  so CDN edges serve a fresh object whenever the file is replaced. Falls back
  to a plain URL when no checksum is available.

  Equivalent to `url(media, conversion, cache_bust: true)`.

  ## Examples

      iex> Media.cdn_url(media)
      "/uploads/images/1/uuid/photo.jpg?vsn=a1b2c3d4"

  """
  @spec cdn_url(t(), atom() | nil) :: String.t()
  def cdn_url(%__MODULE__{} = media, conversion \\ nil) do
    UrlGenerator.cdn_url(media, conversion)
  end

  @doc """
  Get a download URL that triggers a `Content-Disposition: attachment` header.

  For **S3** storage this generates a presigned GET URL with the
  `response-content-disposition` query parameter. For **local disk** storage
  the URL routes through `PhxMediaLibrary.Plug.MediaDownload`.

  Equivalent to `url(media, conversion, download: true)`.
  """
  @spec download_url(t(), atom() | nil, keyword()) :: String.t()
  def download_url(%__MODULE__{} = media, conversion \\ nil, opts \\ []) do
    UrlGenerator.download_url(media, conversion, opts)
  end

  @doc """
  Get a signed, time-limited URL for a media item.

  For **S3** this is an AWS Signature V4 presigned GET URL. For **local disk**
  storage this is an HMAC-signed URL verified by
  `PhxMediaLibrary.Plug.MediaDownload`.

  Equivalent to `url(media, conversion, signed: true)`.

  ## Options

  - `:expires_in`: seconds until the URL expires (default: `3600`).
  - `:download`: also force `Content-Disposition: attachment`.
  """
  @spec signed_url(t(), atom() | nil, keyword()) :: String.t()
  def signed_url(%__MODULE__{} = media, conversion \\ nil, opts \\ []) do
    UrlGenerator.signed_url(media, conversion, opts)
  end

  @doc """
  Get the filesystem path for this media item (local storage only).
  """
  @spec path(t(), atom() | nil) :: String.t() | nil
  def path(%__MODULE__{} = media, conversion \\ nil) do
    PathGenerator.full_path(media, conversion)
  end

  @doc """
  Get the tiny placeholder data URI for progressive loading.
  """
  @spec placeholder(t(), atom() | nil) :: String.t() | nil
  def placeholder(%__MODULE__{} = media, conversion \\ nil) do
    ResponsiveImages.placeholder(media, conversion)
  end

  @doc """
  Get the BlurHash string for a media item, or `nil` if not generated.

  Blurhash must be enabled in config and the `:image` library must be
  available. The hash is stored in `media.responsive_images["blurhash"]`
  after upload.

  Use the `<PhxMediaLibrary.Components.blurhash>` component to render the
  decoded placeholder client-side.

  ## Examples

      iex> Media.blurhash(media)
      "LKO2?V%2Tw=w]~RBVZRi};RPxuwH"

      iex> Media.blurhash(media_without_hash)
      nil

  """
  @spec blurhash(t()) :: String.t() | nil
  def blurhash(%__MODULE__{responsive_images: responsive}) do
    get_in(responsive || %{}, ["blurhash"])
  end

  # custom_properties keys the library maintains itself. The file ones say
  # which files the media owns, where they are, and how they were made.
  @file_properties ~w(webp webp_width webp_height avif conversions_disk cropped_at)
  @reserved_properties @file_properties ++ ["source_url", "focal_point"]

  @doc """
  Merge `properties` into the media's custom properties and save. A `nil`
  value removes that key. Keys may be atoms or strings.

  The keys the library maintains itself (#{Enum.map_join(@reserved_properties, ", ", &"`#{&1}`")})
  are refused with `{:error, {:reserved_properties, keys}}`.

  ## Examples

      {:ok, media} = Media.update_custom_properties(media, %{alt: "Red summer dress", caption: "New in"})
      {:ok, media} = Media.update_custom_properties(media, %{caption: nil})

  """
  @spec update_custom_properties(t(), map()) ::
          {:ok, t()} | {:error, Ecto.Changeset.t() | {:reserved_properties, [String.t()]}}
  def update_custom_properties(%__MODULE__{} = media, properties) when is_map(properties) do
    properties = Map.new(properties, fn {key, value} -> {to_string(key), value} end)

    case reserved_keys(properties, @reserved_properties) do
      [] ->
        {removed, set} = Enum.split_with(properties, fn {_key, value} -> is_nil(value) end)
        removed = Enum.map(removed, &elem(&1, 0))

        update_row(media, fn row ->
          [custom_properties: put_keys(row.custom_properties, set, removed)]
        end)

      reserved ->
        {:error, {:reserved_properties, reserved}}
    end
  end

  @doc false
  # For properties given with a new file. "source_url" and "focal_point" are
  # allowed there: copies carry them over.
  @spec check_new_properties(term()) :: :ok | {:error, {:reserved_properties, [String.t()]}}
  def check_new_properties(%{} = properties) do
    case reserved_keys(properties, @file_properties) do
      [] -> :ok
      reserved -> {:error, {:reserved_properties, reserved}}
    end
  end

  # Not a map (nil, a keyword list): left to the changeset.
  def check_new_properties(_properties), do: :ok

  # Atom keys count too: they are strings once the row is read back.
  defp reserved_keys(properties, reserved),
    do: properties |> Map.keys() |> Enum.map(&to_string/1) |> Enum.filter(&(&1 in reserved))

  @doc """
  Set the alt text image components use for this media (see `alt_text/1`).
  `nil` removes it, falling back to the uploaded name.

  ## Examples

      {:ok, media} = Media.update_alt_text(media, "Red summer dress, front view")

  """
  @spec update_alt_text(t(), String.t() | nil) :: {:ok, t()} | {:error, Ecto.Changeset.t()}
  def update_alt_text(%__MODULE__{} = media, alt),
    do: update_custom_properties(media, %{"alt" => alt})

  @doc """
  The point of the image that cropped conversions keep, as `{x, y}`, or `nil`
  when none is set (see `set_focal_point/2`).

  Where you crop an image with CSS instead, give the browser the same point:

      <img src={PhxMediaLibrary.url(@media)} class="object-cover" style={position(@media)} />

      def position(media) do
        with {x, y} <- PhxMediaLibrary.Media.focal_point(media),
             do: "object-position: \#{x * 100}% \#{y * 100}%"
      end

  ## Examples

      Media.focal_point(media)
      #=> {0.3, 0.2}

  """
  @spec focal_point(t()) :: {number(), number()} | nil
  def focal_point(%__MODULE__{custom_properties: %{"focal_point" => %{"x" => x, "y" => y}}}),
    do: if(Conversion.point?({x, y}), do: {x, y})

  def focal_point(%__MODULE__{}), do: nil

  @doc """
  Set the point of the image that cropped conversions keep, and make those
  conversions again in the background. `{x, y}` are fractions of the width and
  height, from 0 to 1, from the top left of the image as shown: `{0.5, 0.0}` is
  the middle of the top edge. `nil` removes it, and the conversions' `crop:`
  applies again.

  The files keep their names, so browsers and CDNs may show the old ones. Use
  `cache_bust: true` in their URLs, whose fingerprint changes when the new files
  are there. The returned media is `:queued` (see `processing_status/1`); read
  it again to get the new URLs.

  Returns `{:error, {:invalid_focal_point, value}}` for anything else, and
  `{:error, :not_found}` when the media was deleted.

  ## Examples

      {:ok, media} = Media.set_focal_point(media, {0.3, 0.2})
      {:ok, media} = Media.set_focal_point(media, nil)

  """
  @spec set_focal_point(t(), {number(), number()} | nil) ::
          {:ok, t()} | {:error, {:invalid_focal_point, term()} | :not_found | term()}
  def set_focal_point(%__MODULE__{} = media, point) do
    with :ok <- valid_point(point),
         %__MODULE__{} = row <- Config.repo().get(__MODULE__, media.id) do
      # Until its job is done, that may be lost, or was never queued.
      if (row.custom_properties || %{})["focal_point"] == point_map(point) and
           processing_status(row) == :done,
         do: {:ok, row},
         else: put_focal_point(row, point)
    else
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp valid_point(point) do
    if point == nil or Conversion.point?(point),
      do: :ok,
      else: {:error, {:invalid_focal_point, point}}
  end

  defp point_map({x, y}), do: %{"x" => x, "y" => y}
  defp point_map(nil), do: nil

  defp put_focal_point(media, point) do
    conversions = conversions_to_crop(media)

    with {:ok, media} <- save_changes(media, focal_point_changes(media, point, conversions)),
         :ok <- convert(media, conversions),
         do: {:ok, media}
  end

  # All of them while another job isn't done: it may have failed, or fail or be
  # lost later, and the status will be this job's.
  defp conversions_to_crop(media) do
    conversions =
      if image_source?(media),
        do: Model.conversions(media, media.collection_name),
        else: []

    cropped = Enum.filter(conversions, &Conversion.cropped?/1)
    if cropped != [] and processing_status(media) != :done, do: conversions, else: cropped
  end

  defp focal_point_changes(media, point, conversions) do
    properties = Map.delete(media.custom_properties || %{}, "focal_point")

    properties =
      if point, do: Map.put(properties, "focal_point", point_map(point)), else: properties

    queued =
      if conversions == [],
        do: [],
        else: [
          processing_started_at: nil,
          processing_finished_at: nil,
          processing_failed_at: nil,
          processing_error: nil
        ]

    [custom_properties: properties] ++ queued
  end

  defp convert(_media, []), do: :ok

  defp convert(media, conversions) do
    case Config.async_processor().process_async(media, conversions) do
      {:error, _} = error -> error
      _queued -> :ok
    end
  end

  @doc """
  Width and height in pixels of the file served for the original
  (`conversion` nil) or a conversion, or `nil` when unknown.

  For the original this is the served WebP's size when it was capped
  (`webp: [max_dimension: ...]`), otherwise the extracted metadata. For a
  conversion it comes from its responsive variants, when generated.

  Image components use it for the `width`/`height` attributes, so the
  browser reserves the right space before the image loads.

  ## Examples

      Media.dimensions(media)
      #=> {1200, 800}

  """
  @spec dimensions(t(), atom() | String.t() | nil) :: {pos_integer(), pos_integer()} | nil
  def dimensions(media, conversion \\ nil)

  def dimensions(%__MODULE__{custom_properties: %{"webp_width" => w, "webp_height" => h}}, nil)
      when is_integer(w) and is_integer(h),
      do: {w, h}

  def dimensions(%__MODULE__{metadata: %{"width" => w, "height" => h}}, nil)
      when is_integer(w) and is_integer(h),
      do: {w, h}

  def dimensions(%__MODULE__{}, nil), do: nil

  def dimensions(%__MODULE__{} = media, conversion) do
    case media
         |> ResponsiveImages.variants(conversion)
         |> Enum.max_by(& &1["width"], fn -> nil end) do
      %{"width" => w, "height" => h} when is_integer(w) and is_integer(h) -> {w, h}
      _ -> nil
    end
  end

  @doc """
  Alt text for an image: `custom_properties["alt"]` when set, otherwise the
  uploaded file's name made readable ("red-summer_dress.jpg" →
  "red summer dress"). Never a library-chosen stored name such as
  `posts_42_images_<uuid>.jpg`; media uploaded before file naming has no
  `original_file_name`, but its `file_name` is the uploaded name.

  ## Examples

      Media.alt_text(%Media{custom_properties: %{"alt" => "Red summer dress"}})
      #=> "Red summer dress"

      Media.alt_text(%Media{metadata: %{"original_file_name" => "red-summer_dress.jpg"}})
      #=> "red summer dress"

  """
  @spec alt_text(t()) :: String.t()
  def alt_text(%__MODULE__{} = media) do
    case media.custom_properties do
      %{"alt" => alt} when is_binary(alt) ->
        alt

      _ ->
        ((media.metadata || %{})["original_file_name"] || media.file_name || "")
        |> Path.rootname()
        |> String.replace(~r/[-_.]+/, " ")
        |> String.trim()
    end
  end

  @doc """
  The name of the disk the media's conversions and their responsive sizes are
  on: its own `disk`, unless they were stored on another one (see the
  `conversions_disk:` collection option).

  ## Examples

      Media.conversions_disk(media)
      #=> "public"

  """
  @spec conversions_disk(t()) :: String.t()
  def conversions_disk(%__MODULE__{custom_properties: %{"conversions_disk" => disk}})
      when is_binary(disk),
      do: disk

  def conversions_disk(%__MODULE__{disk: disk}), do: disk

  @doc false
  # Whether the media has an image to make conversions and a placeholder from:
  # an image, a PDF a renderer can read, or a video with a poster. Its file is
  # LocalSource.with_source/2.
  @spec image_source?(t()) :: boolean()
  def image_source?(%__MODULE__{} = media) do
    DocumentRenderer.image_source?(media.mime_type) or
      (video?(media) and poster_path(media) != nil and
         PhxMediaLibrary.ImageProcessor.available?())
  end

  @doc false
  @spec video?(t()) :: boolean()
  def video?(%__MODULE__{mime_type: mime_type}),
    do: String.starts_with?(mime_type || "", "video/")

  @doc false
  # `properties` of media on `disk`, recording the disk of its conversions when
  # that is another one. Raises for a disk that isn't configured.
  @spec put_conversions_disk(map(), atom() | String.t() | nil, atom() | String.t()) :: map()
  def put_conversions_disk(properties, conversions_disk, disk) do
    if conversions_disk == nil or to_string(conversions_disk) == to_string(disk) do
      Map.delete(properties, "conversions_disk")
    else
      Config.disk_config(conversions_disk)
      Map.put(properties, "conversions_disk", to_string(conversions_disk))
    end
  end

  @doc false
  # The disk of the original's files (`nil`) or a conversion's.
  @spec disk_of(t(), atom() | String.t() | nil) :: String.t()
  def disk_of(media, nil), do: media.disk
  def disk_of(media, _conversion), do: conversions_disk(media)

  @doc """
  Every storage path this media record owns: the original, named conversions,
  the served WebP and AVIF siblings, responsive variants and the video poster.
  They can be on two disks; see `owned_files/1`.
  """
  @spec owned_paths(t()) :: [String.t()]
  def owned_paths(%__MODULE__{} = media),
    do: media |> owned_files() |> Enum.map(fn {_disk, path} -> path end)

  @doc """
  Every file this media record owns, as `{disk, path}`: conversions and their
  responsive sizes on `conversions_disk/1`, the others on the media's `disk`.
  Used by `delete_files/1` and `mix phx_media_library.clean`.

  ## Examples

      Media.owned_files(media)
      #=> [{"private", "posts/42/<uuid>/photo.jpg"}, {"public", "posts/42/<uuid>/photo_thumb.webp"}]

  """
  @spec owned_files(t()) :: [{String.t(), String.t()}]
  def owned_files(%__MODULE__{} = media) do
    original = PathGenerator.relative_path(media, nil)

    conversions =
      (media.generated_conversions || %{})
      |> Map.keys()
      |> Enum.flat_map(&PathGenerator.conversion_paths(media, &1))

    # The served WebP and the AVIF beside the original, and a video's poster.
    siblings =
      for path <- [
            (media.custom_properties || %{})["webp"],
            (media.custom_properties || %{})["avif"],
            poster_path(media)
          ],
          is_binary(path),
          do: path

    # Compact entries (0.10) derive their paths; older ones list them, as
    # anything else stored with a "path".
    {of_original, of_conversions} =
      media.responsive_images
      |> without_poster()
      |> Enum.split_with(fn {key, _} -> key == "original" end)

    Enum.uniq(
      Enum.map([original | siblings] ++ responsive_paths(media, of_original), &{media.disk, &1}) ++
        Enum.map(
          conversions ++ responsive_paths(media, of_conversions),
          &{conversions_disk(media), &1}
        )
    )
  end

  @doc false
  # The path of a video's poster frame, if it has one. A conversion called
  # :poster keeps its sizes and placeholder in the same entry.
  @spec poster_path(t()) :: String.t() | nil
  def poster_path(%__MODULE__{responsive_images: %{"poster" => %{"path" => path}}})
      when is_binary(path),
      do: path

  def poster_path(%__MODULE__{}), do: nil

  defp without_poster(%{"poster" => %{} = entry} = images),
    do: %{images | "poster" => Map.delete(entry, "path")}

  defp without_poster(images), do: images || %{}

  defp responsive_paths(media, entries) do
    for {key, entry} <- entries,
        path <-
          if(match?(%{"widths" => _}, entry),
            do: ResponsiveImages.paths(media, responsive_source(key)),
            else: paths_in(entry)
          ),
        do: path
  end

  @doc """
  Delete every file a media record, or each of a list, owns (see
  `owned_paths/1`) from storage, without touching the database record.
  Missing files are ignored; a file that can't be deleted is logged as a
  warning and stays in storage. On S3 the files go in bulk requests of up to
  1,000, so a list costs fewer than one call per record.

  ## Examples

      :ok = PhxMediaLibrary.Media.delete_files(media)
      :ok = PhxMediaLibrary.Media.delete_files([media, other])

  """
  @spec delete_files(t() | [t()]) :: :ok
  def delete_files(%__MODULE__{} = media), do: delete_files([media])

  def delete_files(media_items) when is_list(media_items),
    do: media_items |> Enum.flat_map(&owned_files/1) |> delete_stored()

  @doc false
  # Deletes files given as `owned_files/1` does.
  @spec delete_stored([{String.t(), String.t()}]) :: :ok
  def delete_stored(files) do
    files
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    # All disks first: one that isn't configured raises before anything is gone.
    |> Enum.map(fn {disk, paths} -> {Config.storage_adapter(disk), paths} end)
    |> Enum.each(fn {storage, paths} -> StorageWrapper.delete_many(storage, paths) end)
  end

  @doc false
  # The files `before` owned that `now`, the same media rebuilt, doesn't:
  # variants in widths it no longer has, for one. The row is read again, as
  # another process may have given it files since, or moved them to another disk,
  # which can be the same place under another name.
  @spec delete_replaced_files(t(), t()) :: :ok
  def delete_replaced_files(%__MODULE__{} = before, %__MODULE__{} = now) do
    with [_ | _] = replaced <- owned_files(before) -- owned_files(now),
         %__MODULE__{} = row <- Config.repo().get(__MODULE__, now.id) do
      paths = owned_paths(row)
      delete_stored(for {_disk, path} = file <- replaced, path not in paths, do: file)
    end

    :ok
  end

  defp responsive_source("original"), do: nil
  defp responsive_source(conversion), do: conversion

  defp paths_in(%{"variants" => variants} = entry) when is_list(variants),
    do: Enum.flat_map(variants, &paths_in/1) ++ paths_in(Map.delete(entry, "variants"))

  defp paths_in(%{"path" => path}) when is_binary(path), do: [path]
  defp paths_in(list) when is_list(list), do: Enum.flat_map(list, &paths_in/1)
  defp paths_in(_), do: []

  @doc """
  Get the srcset attribute value for responsive images.

  A conversion with the original's shape lists the original's variants
  narrower than itself, then itself (ADR-024). `format` (an extension)
  picks one of several formats; by default the last, safe one. `opts` are
  those of `url/3`, except `:width` and `:download`: `signed: true` signs every
  URL.

  ## Examples

      Media.srcset(media, :preview)
      Media.srcset(media, :preview, "avif")
      Media.srcset(media, :preview, nil, signed: true, expires_in: 300)

  """
  @spec srcset(t(), atom() | nil, String.t() | nil, keyword()) :: String.t() | nil
  def srcset(%__MODULE__{} = media, conversion \\ nil, format \\ nil, opts \\ [])
      when is_binary(format) or is_nil(format) do
    case responsive_variants(media, conversion, format) do
      [] -> nil
      variants -> build_srcset(media, variants, [conversion: conversion] ++ opts)
    end
  end

  @doc """
  The URL of a video's poster frame, or `nil` when it has none. `opts` are
  those of `url/3`, except `:width` and `:download`.

  ## Examples

      Media.poster_url(video)
      #=> "/uploads/posts/42/<uuid>/poster.jpg"

  """
  @spec poster_url(t(), keyword()) :: String.t() | nil
  def poster_url(%__MODULE__{} = media, opts \\ []), do: UrlGenerator.poster_url(media, opts)

  @doc """
  The responsive variants of the original or a conversion, narrowest
  first, each a map with `"width"`, `"height"` and `"path"`. The last one
  is the full-size file. A conversion with the original's shape gets the
  original's variants narrower than itself, then itself. `format` as for
  `srcset/4`.

  ## Examples

      Media.responsive_variants(media, :preview)
      #=> [%{"width" => 160, ...}, %{"width" => 320, ...}, %{"width" => 800, ...}]

  """
  @spec responsive_variants(t(), atom() | String.t() | nil, String.t() | nil) :: [map()]
  def responsive_variants(
        %__MODULE__{responsive_images: responsive} = media,
        conversion,
        format \\ nil
      ) do
    own = ResponsiveImages.variants(media, conversion, format)
    same_disk? = disk_of(media, conversion) == media.disk

    case (responsive || %{})[conversion_key(conversion)] do
      %{"reuses" => "original"} when same_disk? ->
        width = own |> Enum.map(& &1["width"]) |> Enum.max(fn -> 0 end)

        original =
          media
          |> ResponsiveImages.variants(nil, format)
          |> Enum.filter(&(&1["width"] < width))

        Enum.sort_by(original ++ own, & &1["width"])

      _ ->
        Enum.sort_by(own, & &1["width"])
    end
  end

  @doc """
  Check whether a media item has been soft-deleted.
  """
  @spec trashed?(t()) :: boolean()
  def trashed?(%__MODULE__{deleted_at: nil}), do: false
  def trashed?(%__MODULE__{deleted_at: %DateTime{}}), do: true

  @doc """
  Soft-delete a media item by setting `deleted_at`.

  When soft deletes are enabled globally (`config :phx_media_library,
  soft_deletes: true`), this is called automatically by `delete/1`
  instead of permanently removing the record. Files are **not** removed
  from storage until `permanently_delete/1` is called.

  Returns `{:ok, media}` with the updated record, or `{:error, changeset}`.
  """
  @spec soft_delete(t()) :: {:ok, t()} | {:error, Ecto.Changeset.t()}
  def soft_delete(%__MODULE__{} = media) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    media
    |> Ecto.Changeset.change(deleted_at: now)
    |> Config.repo().update()
  end

  @doc """
  Restore a soft-deleted media item by clearing `deleted_at`.

  Returns `{:ok, media}` with the restored record, or `{:error, changeset}`.
  """
  @spec restore(t()) :: {:ok, t()} | {:error, Ecto.Changeset.t()}
  def restore(%__MODULE__{} = media) do
    media
    |> Ecto.Changeset.change(deleted_at: nil)
    |> Config.repo().update()
  end

  @doc """
  Permanently delete a media item and all its files from storage.

  This always performs a hard delete regardless of the soft deletes
  configuration. Use this for:
  - Permanently removing soft-deleted items
  - Force-deleting when soft deletes are enabled

  See also `delete/1` which respects the soft deletes configuration.
  """
  @spec permanently_delete(t()) :: :ok | {:error, term()}
  def permanently_delete(%__MODULE__{} = media) do
    Telemetry.span([:phx_media_library, :delete], %{media: media, permanent: true}, fn ->
      # Delete all files (original + conversions)
      :ok = delete_files(media)

      # Delete database record
      result =
        case Config.repo().delete(media) do
          {:ok, _} -> :ok
          {:error, _} = error -> error
        end

      {result, %{media: media, permanent: true}}
    end)
  end

  @doc """
  Delete a media item.

  When soft deletes are enabled (`config :phx_media_library, soft_deletes: true`),
  this sets the `deleted_at` timestamp instead of removing the record and files.
  Use `permanently_delete/1` to force a hard delete.

  When soft deletes are disabled (the default), this permanently removes
  the record and all associated files from storage.
  """
  @spec delete(t()) :: :ok | {:ok, t()} | {:error, term()}
  def delete(%__MODULE__{} = media) do
    if soft_deletes_enabled?() do
      soft_delete(media)
    else
      permanently_delete(media)
    end
  end

  @doc """
  Verify the integrity of a stored media file by comparing its checksum
  against the stored value.

  Returns `:ok` if the checksums match, `{:error, :checksum_mismatch}` if
  they don't, or `{:error, :no_checksum}` if no checksum was stored.
  """
  @spec verify_integrity(t()) :: :ok | {:error, :checksum_mismatch | :no_checksum | term()}
  def verify_integrity(%__MODULE__{checksum: nil}), do: {:error, :no_checksum}
  def verify_integrity(%__MODULE__{checksum_algorithm: nil}), do: {:error, :no_checksum}

  def verify_integrity(%__MODULE__{} = media) do
    storage = Config.storage_adapter(media.disk)
    relative = PathGenerator.relative_path(media, nil)

    with {:ok, content} <- StorageWrapper.get(storage, relative) do
      computed = compute_checksum(content, media.checksum_algorithm)

      if computed == media.checksum do
        :ok
      else
        {:error, :checksum_mismatch}
      end
    end
  end

  @doc """
  Compute a checksum for binary content using the given algorithm.

  Supported algorithms: `"sha256"` (default), `"md5"`, `"sha1"`.
  """
  @spec compute_checksum(binary(), String.t()) :: String.t()
  def compute_checksum(content, algorithm \\ "sha256") do
    hash_algorithm =
      case algorithm do
        "sha256" -> :sha256
        "sha1" -> :sha
        "md5" -> :md5
        other -> raise "Unsupported checksum algorithm: #{inspect(other)}"
      end

    :crypto.hash(hash_algorithm, content)
    |> Base.encode16(case: :lower)
  end

  @doc """
  Write `changes` to the media's row, or, with `write: false`, only apply
  them to the struct. Processing steps use it so an upload can collect
  every step's changes and write its row once (spec 02, C4); repairs write
  per step.

  Of the maps (`custom_properties`, `metadata`, `generated_conversions`,
  `responsive_images`) it writes the keys that differ from those of `media`, to
  the row as it is now. So two jobs, or a job and an edit, don't undo each
  other's changes. Changes collected with `write: false` are therefore written
  by giving them all to the media they started from.

  It writes what it is given, reserved custom properties included. For
  properties of your own, use `update_custom_properties/2`.

  ## Examples

      {:ok, media} = Media.save_changes(media, custom_properties: %{"alt" => "A dress"})
      {:ok, unsaved} = Media.save_changes(media, [responsive_images: data], write: false)

  """
  @spec save_changes(t(), keyword() | map(), keyword()) ::
          {:ok, t()} | {:error, Ecto.Changeset.t()}
  def save_changes(%__MODULE__{} = media, changes, opts \\ []) do
    changeset = Ecto.Changeset.change(media, changes)

    cond do
      not Keyword.get(opts, :write, true) ->
        {:ok, Ecto.Changeset.apply_changes(changeset)}

      Enum.any?(@maps, &is_map_key(changeset.changes, &1)) ->
        update_row(media, &merge_maps(changeset.changes, media, &1))

      true ->
        Config.repo().update(changeset)
    end
  end

  # `changes`, with the keys changed in its maps put into those of `row`.
  defp merge_maps(changes, media, row) do
    Map.new(changes, fn
      {field, now} when field in @maps ->
        [row, before, now] =
          Enum.map([Map.get(row, field), Map.get(media, field), now], &strings/1)

        {field, merge_keys(row, before, now, &two_level?(field, &1))}

      other ->
        other
    end)
  end

  # Entries whose own keys have different writers too: the sizes and the
  # placeholder of an image, the conversions of two jobs. Not others, such as
  # the x and y of a focal point, which belong together.
  defp two_level?(:responsive_images, _key), do: true
  defp two_level?(:custom_properties, "cropped_at"), do: true
  defp two_level?(_field, _key), do: false

  defp merge_keys(row, before, now, two_level?) do
    set =
      for {key, value} <- now,
          Map.fetch(before, key) != {:ok, value},
          into: %{},
          do: {key, merge_entry(two_level?.(key), row[key], before[key], value)}

    put_keys(row, set, Map.keys(before) -- Map.keys(now))
  end

  defp merge_entry(true, %{} = row, before, %{} = now) do
    before = if is_map(before), do: before, else: %{}
    merge_keys(row, before, now, fn _key -> false end)
  end

  defp merge_entry(_two_level?, _row, _before, now), do: now

  defp put_keys(map, set, removed),
    do: (map || %{}) |> Map.drop(removed) |> Map.merge(Map.new(set))

  # Media just added can have atom keys; the row's are strings.
  defp strings(map), do: Map.new(map || %{}, fn {key, value} -> {to_string(key), value} end)

  @doc false
  # Updates the row with what `changes` gives for it as it is now. No other
  # write comes between.
  @spec update_row(t(), (t() -> map())) :: {:ok, t()} | {:error, Ecto.Changeset.t()}
  def update_row(media, changes) do
    repo = Config.repo()

    query =
      from(m in __MODULE__, where: m.id == ^media.id)
      |> put_query_prefix(Ecto.get_meta(media, :prefix))

    # On SQLite a transaction takes the only write lock when it starts, not when
    # it first writes: that fails if another wrote since it read. A caller's has
    # started already, so there an update that changes nothing takes the lock.
    sqlite? = repo.__adapter__() == Ecto.Adapters.SQLite3
    opts = if sqlite?, do: [mode: :immediate], else: []

    if sqlite? and repo.in_transaction?(),
      do: repo.update_all(update(query, [m], set: [id: m.id]), [])

    # Not FOR UPDATE, which waits for inserts that reference the media, as this
    # update doesn't.
    query = if sqlite?, do: query, else: lock(query, "FOR NO KEY UPDATE")

    result = repo.transaction(fn -> update_current(repo, repo.one(query), changes) end, opts)

    case result do
      # The row is gone: this raises, as any update does, but not within the
      # transaction above, which would end one the caller is in.
      {:ok, nil} -> media |> change(changes.(media)) |> repo.update()
      {:ok, result} -> result
      error -> error
    end
  end

  defp update_current(_repo, nil, _changes), do: nil
  defp update_current(repo, row, changes), do: row |> change(changes.(row)) |> repo.update()

  @doc """
  The state of the media's background work (conversions, placeholders):

  - `:queued`: waiting for its job
  - `:processing`: its job is running
  - `:done`: finished, or there was nothing to do
  - `:failed`: its job failed; `processing_error` says why, and a retry
    starts it again

  ## Examples

      PhxMediaLibrary.Media.processing_status(media)
      #=> :done

  """
  @spec processing_status(t()) :: :queued | :processing | :done | :failed
  def processing_status(%__MODULE__{} = media) do
    cond do
      media.processing_failed_at -> :failed
      media.processing_finished_at -> :done
      media.processing_started_at -> :processing
      true -> :queued
    end
  end

  @doc """
  The name the file was uploaded with: `metadata["original_file_name"]`,
  or for media from before file naming, its `file_name`.

  ## Examples

      PhxMediaLibrary.Media.original_file_name(media)
      #=> "Summer dress.jpg"

  """
  @spec original_file_name(t()) :: String.t()
  def original_file_name(%__MODULE__{} = media),
    do: (media.metadata || %{})["original_file_name"] || media.file_name

  @doc """
  Check if a conversion has been generated.
  """
  @spec has_conversion?(t(), atom()) :: boolean()
  def has_conversion?(%__MODULE__{generated_conversions: conversions}, name) do
    Map.get(conversions || %{}, to_string(name), false) not in [false, nil]
  end

  @doc """
  Returns whether soft deletes are enabled globally.
  """
  @spec soft_deletes_enabled?() :: boolean()
  def soft_deletes_enabled? do
    Application.get_env(:phx_media_library, :soft_deletes, false)
  end

  @doc """
  Adds a `WHERE deleted_at IS NULL` clause to the query when soft deletes
  are enabled. Returns the query unchanged otherwise.
  """
  @spec exclude_trashed(Ecto.Query.t()) :: Ecto.Query.t()
  def exclude_trashed(query) do
    if soft_deletes_enabled?() do
      where(query, [m], is_nil(m.deleted_at))
    else
      query
    end
  end

  @doc """
  Adds a `WHERE deleted_at IS NOT NULL` clause to only return trashed items.
  """
  @spec only_trashed(Ecto.Query.t()) :: Ecto.Query.t()
  def only_trashed(query) do
    where(query, [m], not is_nil(m.deleted_at))
  end

  # Private functions

  defp conversion_key(nil), do: "original"
  defp conversion_key(conversion), do: to_string(conversion)

  defp build_srcset(media, sizes, opts) do
    Enum.map_join(sizes, ", ", fn %{"width" => width, "path" => path} ->
      "#{UrlGenerator.url_for_path(media, path, opts)} #{width}w"
    end)
  end
end
