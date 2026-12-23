defmodule PhxMediaLibrary.Conversions do
  @moduledoc """
  Runs a media item's conversions, then its placeholders. Async
  processors call it; so can your own jobs:

      PhxMediaLibrary.Conversions.process(media, PhxMediaLibrary.Model.conversions(media, media.collection_name))
  """

  alias PhxMediaLibrary.{
    Config,
    Conversion,
    DocumentRenderer,
    LocalSource,
    Media,
    Model,
    PathGenerator,
    Pipeline,
    ResponsiveImages,
    StorageWrapper,
    Telemetry,
    TempFiles
  }

  require Logger

  @doc """
  Process all conversions for a media item, then make its placeholders (see
  `PhxMediaLibrary.Pipeline.placeholder/2`). With no conversions, only the
  placeholders are made.

  The source is read from local disk, or fetched into a temporary file for
  storage without a local path (S3, memory). Conversions that succeed are
  recorded even when others fail.

  Returns `:ok` when every conversion succeeded, otherwise
  `{:error, {:conversions_failed, failures}}` (logged as a warning) so that
  job runners such as Oban retry.
  """
  @spec process(Media.t(), [Conversion.t()]) :: :ok | {:error, term()}
  def process(%Media{} = media, conversions) do
    # Re-read fresh: between enqueue and processing the media may have been
    # deleted or updated (a real race, and common with async tasks in tests).
    # Working from the current row avoids Ecto.StaleEntryError on the conversion
    # and responsive updates below.
    case Config.repo().get(Media, media.id) do
      nil ->
        Logger.debug(
          "[PhxMediaLibrary] media #{inspect(media.id)} no longer exists, skipping conversions"
        )

        :ok

      # The job's start is its one extra write; what it makes and how it
      # ended go into one final update (spec 02, C4 and F6).
      fresh ->
        with {:ok, media} <- start(fresh) do
          result = run_and_finish(media, conversions)
          follow_changes(media, conversions, result)
        end
    end
  end

  defp run_and_finish(media, conversions) do
    {changes, result} = run(media, conversions)
    finish(media, changes, result)
  end

  # The focal point may have been set while this ran, and the job that was
  # queued for it may have ended first: the files are then the old ones. Or the
  # conversions were moved to another disk, and what this made is on the old
  # one. After a failure all are made again, so its status isn't lost.
  defp follow_changes(_media, [], result), do: result

  defp follow_changes(media, conversions, result) do
    now = Config.repo().get(Media, media.id) || media

    case outdated(media, now, conversions) do
      [] ->
        result

      outdated ->
        result = process(now, if(result == :ok, do: outdated, else: conversions))
        delete_moved(now, Media.conversions_disk(media))
        result
    end
  end

  defp delete_moved(now, disk),
    do: if(Media.conversions_disk(now) != disk, do: Pipeline.delete_left_behind(now, disk))

  defp outdated(media, now, conversions) do
    cond do
      Media.conversions_disk(now) != Media.conversions_disk(media) -> conversions
      Media.focal_point(now) == Media.focal_point(media) -> []
      true -> Enum.filter(conversions, &Conversion.cropped?/1)
    end
  end

  defp start(media) do
    case Media.save_changes(media,
           processing_started_at: now(),
           processing_finished_at: nil,
           processing_failed_at: nil,
           processing_error: nil
         ) do
      {:ok, media} -> {:ok, media}
      {:error, reason} -> {:error, {:record_update_failed, reason}}
    end
  end

  # What the job makes, as changes for the final update, and how it ended.
  # Files that aren't images (or PDFs with a renderer) have nothing to make;
  # placeholders alone never fail the job.
  defp run(media, conversions) do
    if DocumentRenderer.image_source?(media.mime_type) do
      make = fn source -> TempFiles.with_dir(&run(media, conversions, source, &1)) end

      case LocalSource.with_source(media, make) do
        {changes, result} when is_list(changes) -> {changes, result}
        {:error, reason} -> unreadable(media, conversions, reason)
      end
    else
      {[], :ok}
    end
  end

  # With only a placeholder to make there is nothing to retry for: log it and
  # finish.
  defp unreadable(media, [], reason) do
    if copies_missing?(media) do
      {[], {:error, reason}}
    else
      Logger.warning(
        "[PhxMediaLibrary] placeholder failed for media #{inspect(media.id)}: #{inspect(reason)}"
      )

      {[], :ok}
    end
  end

  defp unreadable(_media, _conversions, reason), do: {[], {:error, reason}}

  # `dir` keeps what the job makes until it ends: the variants and
  # placeholders of a conversion are made from its file there, not from a
  # copy fetched back from storage (spec 04).
  defp run(media, conversions, source, dir) do
    media = derive_original(media, source)

    {derived, result} =
      if conversions == [],
        do: {derive(media, &generate_placeholders(&1, [], source, dir)), :ok},
        else: convert(media, conversions, source, dir)

    changes =
      derived
      |> Map.take([:custom_properties, :generated_conversions, :responsive_images])
      |> Enum.to_list()

    {changes, result}
  end

  # The original's WebP, AVIF, variants and BlurHash the record doesn't have yet:
  # an upload made them already; an import (PhxMediaLibrary.import_media/2)
  # leaves them to this job. Each step skips what its settings turn off.
  defp derive_original(media, source) do
    steps = [source: source, write: false]
    props = media.custom_properties || %{}

    media
    |> derive_unless(is_binary(props["webp"]), &Pipeline.webp(&1, steps))
    |> derive_unless(is_binary(props["avif"]), &Pipeline.avif(&1, steps))
    |> derive_unless(ResponsiveImages.formats(media, nil) != [], &Pipeline.responsive(&1, steps))
    |> derive_unless(
      is_binary((media.responsive_images || %{})["blurhash"]),
      &Pipeline.blurhash(&1, steps)
    )
  end

  # Whether derive_original/2 has yet to make any of them: an import or direct
  # upload, whose WebP, AVIF and variants only this job makes.
  defp copies_missing?(media) do
    props = media.custom_properties || %{}

    Pipeline.copies_original?(media, media.mime_type, media.collection_name) and
      not is_binary(props["webp"]) and not is_binary(props["avif"]) and
      ResponsiveImages.formats(media, nil) == [] and
      not is_binary((media.responsive_images || %{})["blurhash"])
  end

  defp derive_unless(media, true, _step), do: media
  defp derive_unless(media, false, step), do: derive(media, step)

  defp finish(media, changes, result) do
    status =
      case result do
        :ok -> [processing_finished_at: now()]
        {:error, reason} -> [processing_failed_at: now(), processing_error: describe(reason)]
      end

    with :ok <- record(media, changes ++ status) do
      Media.delete_replaced_files(media, struct(media, changes))
      result
    end
  end

  defp describe(reason), do: reason |> inspect(limit: 20) |> String.slice(0, 1_000)

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)

  # Returns the media with what it made, and how the conversions went.
  defp convert(%Media{} = media, conversions, original_path, dir) do
    processor = Config.image_processor()
    tools = {processor, Config.storage_adapter(Media.conversions_disk(media)), dir}
    plans = Enum.map(conversions, &plan(media, &1, processor))

    case processor.open(original_path) do
      {:ok, image} ->
        results = Enum.map(plans, &process_conversion(media, image, &1, tools))

        generated =
          for {{conversion, _formats, recorded}, {:ok, _name}} <- Enum.zip(plans, results),
              into: %{},
              do: {to_string(conversion.name), recorded}

        made = for {{conversion, _, _}, {:ok, _}} <- Enum.zip(plans, results), do: conversion

        # The responsive variants and placeholders go into the same struct
        # (`write: false`), so the job writes the row once (spec 02, C4).
        derived =
          %{media | generated_conversions: Map.merge(media.generated_conversions, generated)}
          |> Map.put(:custom_properties, with_crops(media, made))
          |> derive(&maybe_generate_responsive_for_conversions(&1, results, dir))
          |> derive(&generate_placeholders(&1, results, original_path, dir))

        {derived, conversion_failures(media, results)}

      {:error, _reason} = error ->
        {media, error}
    end
  end

  defp conversion_failures(media, results) do
    case Enum.reject(results, &match?({:ok, _}, &1)) do
      [] ->
        :ok

      failures ->
        Logger.warning(
          "[PhxMediaLibrary] conversions failed for media #{inspect(media.id)}: " <>
            inspect(failures)
        )

        {:error, {:conversions_failed, failures}}
    end
  end

  @doc """
  Process a single conversion.
  """
  @spec process_single(Media.t(), Conversion.t()) :: :ok | {:error, term()}
  def process_single(%Media{} = media, %Conversion{} = conversion) do
    LocalSource.with_source(media, fn source ->
      TempFiles.with_dir(&process_single(media, conversion, source, &1))
    end)
  end

  defp process_single(%Media{} = media, %Conversion{} = conversion, original_path, dir) do
    processor = Config.image_processor()
    tools = {processor, Config.storage_adapter(Media.conversions_disk(media)), dir}
    {conversion, _formats, recorded} = plan = plan(media, conversion, processor)

    with {:ok, image} <- processor.open(original_path),
         {:ok, _} <- process_conversion(media, image, plan, tools) do
      updated = Map.put(media.generated_conversions, to_string(conversion.name), recorded)

      record(media,
        generated_conversions: updated,
        custom_properties: with_crops(media, [conversion])
      )
    end
  end

  # A conversion with the formats it is made in (Model.formats/4, without
  # those the image processor can't write) and what generated_conversions
  # will record for it.
  defp plan(media, %Conversion{} = conversion, processor) do
    formats =
      media
      |> Model.formats(media.collection_name, media.mime_type, conversion)
      |> writable(processor)

    {conversion, formats, recorded(media, formats)}
  end

  # AVIF needs a libvips built with it; without, the other formats are
  # still made. A list of nothing writable is kept, so the conversion fails.
  defp writable(formats, processor) do
    case Enum.filter(formats, &writable?(&1, processor)) do
      ^formats ->
        formats

      [] ->
        formats

      writable ->
        if Keyword.has_key?(formats, :avif), do: PhxMediaLibrary.Avif.log_unsupported_once()
        writable
    end
  end

  defp writable?({:original, _opts}, _processor), do: true

  defp writable?({format, _opts}, processor),
    do: PhxMediaLibrary.ImageProcessor.supports_format?(processor, format)

  defp process_conversion(media, image, {conversion, formats, recorded}, tools) do
    {processor, storage, _dir} = tools
    telemetry_metadata = %{media: media, conversion: conversion.name}

    Telemetry.span([:phx_media_library, :conversion], telemetry_metadata, fn ->
      paths =
        PathGenerator.conversion_paths(
          with_recorded(media, conversion, recorded),
          conversion.name
        )

      previous_paths = previous_paths(media, conversion)

      result =
        with {:ok, converted} <-
               processor.apply_conversion(image, with_focal_point(conversion, media)),
             :ok <- store_formats(converted, Enum.zip(formats, paths), conversion, tools) do
          # Rebuilt in other formats: the old files are no longer owned.
          Enum.each(previous_paths -- paths, &StorageWrapper.delete(storage, &1))
          {:ok, conversion.name}
        else
          error -> {:error, {conversion.name, error}}
        end

      stop_metadata =
        case result do
          {:ok, name} -> %{conversion: name}
          {:error, reason} -> %{error: reason}
        end

      {result, stop_metadata}
    end)
  end

  # The custom properties, with the point each conversion in `made` was cropped
  # around: its URL gets a new fingerprint when the file is new, not when the
  # point is set (UrlGenerator.url_for_path/3).
  defp with_crops(media, made) do
    properties = media.custom_properties || %{}

    crops =
      Enum.reduce(made, properties["cropped_at"] || %{}, fn conversion, crops ->
        case Conversion.cropped?(conversion) && Media.focal_point(media) do
          {x, y} -> Map.put(crops, to_string(conversion.name), [x, y])
          _none -> Map.delete(crops, to_string(conversion.name))
        end
      end)

    if crops == %{},
      do: Map.delete(properties, "cropped_at"),
      else: Map.put(properties, "cropped_at", crops)
  end

  # The image's own point wins over the conversion's crop:.
  defp with_focal_point(conversion, media) do
    point = Media.focal_point(media)

    if point && Conversion.cropped?(conversion),
      do: %{conversion | crop: point},
      else: conversion
  end

  # The resized image, saved in each format to its path. A format's own
  # quality wins over the conversion's.
  defp store_formats(image, formats_and_paths, conversion, tools) do
    Enum.reduce_while(formats_and_paths, :ok, fn {{format, opts}, path}, :ok ->
      case store_format(
             image,
             format,
             opts[:quality] || conversion.quality,
             conversion,
             path,
             tools
           ) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp store_format(image, format, quality, conversion, path, {processor, storage, dir}) do
    local = local_path(dir, conversion.name, path)
    opts = Enum.reject([format: format, quality: quality], fn {_, v} -> is_nil(v) end)

    with {:ok, _} <- processor.save(image, local, opts),
         {:ok, content} <- File.read(local),
         do: StorageWrapper.put(storage, path, content)
  end

  # Where the conversion was stored before, if it was generated already.
  defp previous_paths(media, conversion) do
    if Map.has_key?(media.generated_conversions || %{}, to_string(conversion.name)),
      do: PathGenerator.conversion_paths(media, conversion.name),
      else: []
  end

  # What generated_conversions records for a conversion, which
  # PathGenerator turns into its files' extensions: for one format, its
  # extension, or `true` for the original's (as before 0.10); for several,
  # their extensions in priority order.
  defp recorded(_media, [{format, _opts}]), do: extension(format)

  defp recorded(media, formats) do
    original =
      media |> PathGenerator.relative_path(nil) |> Path.extname() |> String.trim_leading(".")

    Enum.map(formats, fn {format, _opts} ->
      if format == :original, do: original, else: extension(format)
    end)
  end

  defp extension(:original), do: true
  defp extension(format), do: Atom.to_string(format)

  defp with_recorded(%Media{} = media, %Conversion{} = conversion, recorded) do
    recorded = Map.put(media.generated_conversions || %{}, to_string(conversion.name), recorded)
    %{media | generated_conversions: recorded}
  end

  # The files exist only if the record says so: a failed write fails the
  # job, so it can be retried.
  defp record(%Media{} = media, changes) do
    case Media.save_changes(media, changes) do
      {:ok, _media} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[PhxMediaLibrary] could not record the conversions of media #{inspect(media.id)}: " <>
            inspect(reason)
        )

        {:error, {:record_update_failed, reason}}
    end
  end

  # Responsive variants of the new conversions (see
  # Model.conversion_responsive?/2 for when), with the collection's widths.
  defp maybe_generate_responsive_for_conversions(media, results, dir) do
    case successful_conversion_names(results) do
      [] ->
        :skipped

      names ->
        Pipeline.responsive(media,
          of: names,
          images: local_images(media, names, dir),
          write: false
        )
    end
  end

  # Placeholders for the original and the new conversions (crops).
  defp generate_placeholders(media, results, source, dir) do
    names = successful_conversion_names(results)
    images = media |> local_images(names, dir) |> Map.put(nil, source)
    Pipeline.placeholder(media, of: [nil | names], images: images, write: false)
  end

  # The local files of conversions just made, by name: the format their
  # plain path names, as LocalSource.with_path/3 would fetch.
  defp local_images(media, names, dir) do
    Map.new(names, fn name ->
      {to_string(name), local_path(dir, name, PathGenerator.relative_path(media, name))}
    end)
  end

  # A failed or skipped step leaves the media as it was.
  defp derive(media, step) do
    case step.(media) do
      {:ok, %Media{} = derived} -> derived
      _skipped_or_failed -> media
    end
  end

  defp successful_conversion_names(results) do
    results
    |> Enum.filter(&match?({:ok, _}, &1))
    |> Enum.map(fn {:ok, name} -> name end)
  end

  # Named by the conversion, as a path generator may give two conversions the
  # same file name in different folders. Encoded, as a name may have a slash.
  defp local_path(dir, name, stored_path) do
    name = name |> to_string() |> URI.encode_www_form()
    Path.join(dir, name <> Path.extname(stored_path))
  end
end
