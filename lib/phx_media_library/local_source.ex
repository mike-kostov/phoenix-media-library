defmodule PhxMediaLibrary.LocalSource do
  @moduledoc """
  Gives image processing a local file to read, whatever the storage.

  Image processors (libvips) read from the filesystem. Local disks expose a
  path directly; remote storage such as S3 (and the in-memory adapter) has
  none, so the file is fetched into a temporary file for the duration of the
  callback and deleted afterwards.

      PhxMediaLibrary.LocalSource.with_path(media, :thumb, fn path -> Image.open(path) end)
  """

  alias PhxMediaLibrary.{
    Config,
    DocumentRenderer,
    Media,
    PathGenerator,
    StorageWrapper,
    TempFiles
  }

  # The rendered first page of a PDF: big enough for any conversion.
  @document_page_size 2048

  @doc """
  Call `fun` with a local path to the media's original (`conversion` nil) or
  to a generated conversion, returning whatever `fun` returns.

  Returns `{:error, reason}` without calling `fun` when the file can't be
  fetched from storage.

  ## Examples

      PhxMediaLibrary.LocalSource.with_path(media, nil, fn path ->
        Image.open(path)
      end)

  """
  @spec with_path(Media.t(), atom() | String.t() | nil, (String.t() -> result)) ::
          result | {:error, term()}
        when result: term()
  def with_path(%Media{} = media, conversion, fun) when is_function(fun, 1) do
    path = PathGenerator.relative_path(media, conversion)
    with_stored_path(%{media | disk: Media.disk_of(media, conversion)}, path, fun)
  end

  @doc """
  Call `fun` with a local image of the media's original: the original
  itself, or for a PDF its first page rendered as a PNG (see
  `PhxMediaLibrary.DocumentRenderer`).

  ## Examples

      PhxMediaLibrary.LocalSource.with_image(media, &Image.open/1)

  """
  @spec with_image(Media.t(), (String.t() -> result)) :: result | {:error, term()}
        when result: term()
  def with_image(%Media{} = media, fun) when is_function(fun, 1) do
    with_path(media, nil, &as_image(&1, media.mime_type, fun))
  end

  @doc """
  Call `fun` with a local image to make new files from: the original
  (see `with_image/2`), or, when `keep_original: false` deleted it, the
  served WebP, which is then the only full copy. Returns
  `{:error, :not_found}` without calling `fun` when neither is stored.

  ## Examples

      PhxMediaLibrary.LocalSource.with_source(media, &Image.open/1)

  """
  @spec with_source(Media.t(), (String.t() -> result)) :: result | {:error, term()}
        when result: term()
  def with_source(%Media{} = media, fun) when is_function(fun, 1) do
    storage = Config.storage_adapter(media.disk)
    webp = (media.custom_properties || %{})["webp"]

    cond do
      StorageWrapper.exists?(storage, PathGenerator.relative_path(media, nil)) ->
        with_image(media, fun)

      is_binary(webp) and StorageWrapper.exists?(storage, webp) ->
        with_stored_path(media, webp, fun)

      true ->
        {:error, :not_found}
    end
  end

  @doc """
  Call `fun` with `path` when it is an image, or with its first page as a
  PNG when it is a PDF a renderer can read (see `with_image/2`).

  ## Examples

      PhxMediaLibrary.LocalSource.as_image(upload_path, "application/pdf", &Image.open/1)

  """
  @spec as_image(String.t(), String.t() | nil, (String.t() -> result)) ::
          result | {:error, term()}
        when result: term()
  def as_image(path, mime_type, fun) when is_function(fun, 1) do
    if DocumentRenderer.renderable?(mime_type) do
      TempFiles.with_dir(&with_first_page(path, Path.join(&1, "page.png"), fun))
    else
      fun.(path)
    end
  end

  defp with_first_page(document, page, fun) do
    renderer = Config.document_renderer()

    with :ok <- renderer.render_first_page(document, page, size: @document_page_size),
         do: fun.(page)
  end

  @doc """
  Like `with_path/3`, for any file on the media's `disk`, by its storage path
  (its WebP, a responsive variant of the original, ...).

  ## Examples

      PhxMediaLibrary.LocalSource.with_stored_path(media, media.custom_properties["webp"], &File.stat/1)

  """
  @spec with_stored_path(Media.t(), String.t(), (String.t() -> result)) ::
          result | {:error, term()}
        when result: term()
  def with_stored_path(%Media{} = media, relative, fun) when is_function(fun, 1) do
    storage = Config.storage_adapter(media.disk)
    Code.ensure_loaded(storage.adapter)

    # Adapters without local files (S3) may still define path/2, as nil.
    local =
      if function_exported?(storage.adapter, :path, 2),
        do: storage.adapter.path(relative, storage.config)

    if is_binary(local), do: fun.(local), else: with_fetched_copy(storage, relative, fun)
  end

  defp with_fetched_copy(storage, relative, fun) do
    with {:ok, content} <- StorageWrapper.get(storage, relative) do
      name = "source" <> Path.extname(relative)
      TempFiles.with_dir(&with_written(Path.join(&1, name), content, fun))
    end
  end

  defp with_written(path, content, fun),
    do: with(:ok <- File.write(path, content), do: fun.(path))
end
