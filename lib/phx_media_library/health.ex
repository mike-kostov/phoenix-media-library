defmodule PhxMediaLibrary.Health do
  @moduledoc """
  Health checks for stored media, and the repair for each problem.

  `check/2` inspects one media item and returns its issues; `repair/2` fixes
  one issue by running the matching `PhxMediaLibrary.Pipeline` step, the
  same code uploads use. `mix phx_media_library.doctor` is built on this
  module; you can also call it from your own code (a scheduled job, an admin
  page):

      for issue <- PhxMediaLibrary.Health.check(media), not PhxMediaLibrary.Health.error?(issue) do
        PhxMediaLibrary.Health.repair(media, issue)
      end

  ## Issues

  | Issue                          | Severity   | Repair                        |
  |--------------------------------|------------|-------------------------------|
  | `:no_files`                    | error      | delete the record (`--fix`)   |
  | `:missing_original`            | error      | none, restore from backup     |
  | `:checksum_mismatch`           | error      | none, restore from backup     |
  | `:missing_poster`              | repairable | `Pipeline.poster/2`           |
  | `{:missing_conversions, names}`| repairable | `Pipeline.conversions/2`      |
  | `:missing_webp`                | repairable | `Pipeline.webp/2`             |
  | `:missing_avif`                | repairable | `Pipeline.avif/2`             |
  | `:missing_placeholder`         | repairable | `Pipeline.placeholder/2`      |
  | `:outdated_placeholder`        | repairable | `Pipeline.placeholder/2`      |
  | `:missing_responsive`          | repairable | `Pipeline.responsive/2`       |
  | `:missing_blurhash`            | repairable | `Pipeline.blurhash/2`         |
  | `:missing_metadata`            | repairable | `Pipeline.metadata/2`         |
  | `:needs_rename`                | repairable | `Pipeline.rename/2`           |
  | `:original_not_dropped`        | repairable | `Pipeline.drop_original/2`    |

  Missing derivatives are only reported when there is something to
  rebuild them from: the original, or the served WebP when
  `keep_original: false` deleted the original (spec 02, B14). When both are
  gone, that is `:missing_original`. A missing WebP needs the original. A
  video's poster is reported when it is lost, not when the video never had
  one.
  """

  import Ecto.Query

  alias PhxMediaLibrary.{
    Config,
    Media,
    Model,
    ModelRegistry,
    PathGenerator,
    Pipeline,
    ResponsiveImages,
    StorageWrapper
  }

  @typedoc "A problem found by `check/2`."
  @type issue ::
          :no_files
          | :missing_original
          | :checksum_mismatch
          | :missing_poster
          | {:missing_conversions, [String.t()]}
          | :missing_webp
          | :missing_avif
          | :missing_placeholder
          | :outdated_placeholder
          | :missing_responsive
          | :missing_blurhash
          | :missing_metadata
          | :needs_rename
          | :original_not_dropped

  @doc """
  The issues of one media item, most fundamental first.

  Checks file existence through the media's storage adapter (one request
  per file on S3).

  ## Options

    * `:deep`: also verify the checksum, which reads the whole file

  ## Examples

      PhxMediaLibrary.Health.check(media)
      #=> [{:missing_conversions, ["thumb"]}, :needs_rename]

  """
  @spec check(Media.t(), keyword()) :: [issue()]
  def check(%Media{} = media, opts \\ []) do
    present =
      for {disk, path} <- Media.owned_files(media),
          disk |> Config.storage_adapter() |> StorageWrapper.exists?(path),
          do: path

    if present == [] do
      [:no_files]
    else
      original? = PathGenerator.relative_path(media, nil) in present

      poster = poster_issue(media, present, original?)

      # The served WebP stands in for the original, which may have been deleted.
      whole? = original? or (media.custom_properties || %{})["webp"] in present

      # What new files are made from (LocalSource.with_source/2). A lost poster
      # is made again first.
      source? =
        if Media.video?(media),
          do: poster != nil or Media.poster_path(media) in present,
          else: whole?

      [
        unless(whole?, do: original_issue(media)),
        checksum_issue(media, opts),
        poster,
        conversions_issue(media, present, source?),
        webp_issue(media, present, original?),
        avif_issue(media, present, source?),
        placeholder_issue(media, source?),
        responsive_issue(media, present, source?),
        blurhash_issue(media, source?),
        metadata_issue(media),
        name_issue(media),
        drop_issue(media, original?)
      ]
      |> Enum.reject(&is_nil/1)
      |> without_still_copies(media)
    end
  end

  # An animated image has no WebP, AVIF or variants on purpose. Asked last, as
  # it may have to fetch the file.
  @still_issues [:missing_webp, :missing_avif, :missing_responsive]

  defp without_still_copies(issues, media) do
    if Enum.any?(issues, &(&1 in @still_issues)) and Pipeline.animated?(media),
      do: issues -- @still_issues,
      else: issues
  end

  @doc """
  Whether an issue is an error (data lost or corrupt) rather than something
  a repair can rebuild.

  ## Examples

      iex> PhxMediaLibrary.Health.error?(:no_files)
      true

      iex> PhxMediaLibrary.Health.error?(:missing_webp)
      false

  """
  @spec error?(issue()) :: boolean()
  def error?(issue), do: issue in [:no_files, :missing_original, :checksum_mismatch]

  @doc """
  Repair one issue. `:no_files` deletes the record; `:missing_original` and
  `:checksum_mismatch` can't be repaired.

  ## Examples

      {:ok, media} = PhxMediaLibrary.Health.repair(media, :missing_webp)

  """
  @spec repair(Media.t(), issue()) :: :ok | {:ok, Media.t()} | {:skip, atom()} | {:error, term()}
  def repair(%Media{} = media, {:missing_conversions, names}),
    do: Pipeline.conversions(media, only: names)

  def repair(media, :missing_poster), do: Pipeline.poster(media)
  def repair(media, :missing_webp), do: Pipeline.webp(media)
  def repair(media, :missing_avif), do: Pipeline.avif(media)
  def repair(media, :missing_placeholder), do: Pipeline.placeholder(media)
  def repair(media, :outdated_placeholder), do: Pipeline.placeholder(media)

  def repair(media, :missing_responsive),
    do: Pipeline.responsive(media, of: [nil | Map.keys(media.generated_conversions || %{})])

  def repair(media, :missing_blurhash), do: Pipeline.blurhash(media)
  def repair(media, :missing_metadata), do: Pipeline.metadata(media)
  def repair(media, :needs_rename), do: Pipeline.rename(media)
  def repair(media, :original_not_dropped), do: Pipeline.drop_original(media)
  def repair(media, :no_files), do: Media.permanently_delete(media)
  def repair(_media, :missing_original), do: {:error, :not_repairable}
  def repair(_media, :checksum_mismatch), do: {:error, :not_repairable}

  @doc """
  IDs of parent records that media points at but that no longer exist, per
  `mediable_type`. Types whose model can't be found are listed under
  `:unknown_types`.

  ## Examples

      PhxMediaLibrary.Health.orphaned_parents()
      #=> %{orphans: %{"posts" => [17, 23]}, unknown_types: ["legacy_things"]}

  """
  @spec orphaned_parents() :: %{orphans: %{String.t() => [term()]}, unknown_types: [String.t()]}
  def orphaned_parents do
    repo = Config.repo()
    types = repo.all(from(m in Media, distinct: true, select: m.mediable_type))

    Enum.reduce(types, %{orphans: %{}, unknown_types: []}, &add_orphans(repo, &1, &2))
  end

  defp add_orphans(repo, type, acc) do
    case parent_module(type) do
      nil ->
        Map.update!(acc, :unknown_types, &[type | &1])

      module ->
        case missing_parent_ids(repo, type, module) do
          [] -> acc
          ids -> put_in(acc, [:orphans, type], ids)
        end
    end
  end

  defp parent_module(type) do
    with {:ok, module} <- ModelRegistry.find_model_module(type),
         true <- function_exported?(module, :__schema__, 1) do
      module
    else
      _ -> nil
    end
  end

  defp missing_parent_ids(repo, type, module) do
    media_parent_ids =
      repo.all(
        from(m in Media, where: m.mediable_type == ^type, distinct: true, select: m.mediable_id)
      )

    [primary_key | _] = module.__schema__(:primary_key)

    existing =
      from(s in {module.__schema__(:source), module})
      |> select([s], field(s, ^primary_key))
      |> repo.all()
      |> MapSet.new()

    Enum.reject(media_parent_ids, &MapSet.member?(existing, &1))
  end

  # -- Individual checks -------------------------------------------------------

  # exists?/2 also says no when the storage can't be reached, so it is asked
  # again in a way that tells the two apart.
  defp original_issue(media) do
    whole = [PathGenerator.relative_path(media, nil), (media.custom_properties || %{})["webp"]]

    gone? =
      for {disk, path} <- Media.owned_files(media), path in whole do
        disk |> Config.storage_adapter() |> StorageWrapper.stat(path, 1)
      end
      |> Enum.all?(&(&1 in [{:error, :not_found}, {:error, :enoent}]))

    if gone?, do: :missing_original
  end

  defp checksum_issue(media, opts) do
    if Keyword.get(opts, :deep) == true and is_binary(media.checksum) and
         Media.verify_integrity(media) == {:error, :checksum_mismatch},
       do: :checksum_mismatch
  end

  defp poster_issue(media, present, original?) do
    poster = Media.poster_path(media)

    if original? and Media.video?(media) and poster != nil and poster not in present and
         Config.video_processor().available?(),
       do: :missing_poster
  end

  defp conversions_issue(media, present, true = _source?) do
    if Media.image_source?(media) do
      missing =
        media
        |> Model.conversions(media.collection_name)
        |> Enum.map(&to_string(&1.name))
        |> Enum.reject(
          &Enum.all?(PathGenerator.conversion_paths(media, &1), fn p -> p in present end)
        )

      if missing != [], do: {:missing_conversions, missing}
    end
  end

  defp conversions_issue(_media, _present, false), do: nil

  defp webp_issue(media, present, true = _original?) do
    settings = Model.webp_settings(media, media.collection_name)

    expected? =
      Keyword.get(settings, :enabled, false) and
        PhxMediaLibrary.Webp.convertible?(media.mime_type)

    webp = (media.custom_properties || %{})["webp"]
    if expected? and webp not in present, do: :missing_webp
  end

  defp webp_issue(_media, _present, false), do: nil

  defp avif_issue(media, present, true = _source?) do
    settings = Model.avif_settings(media, media.collection_name)

    expected? =
      Keyword.get(settings, :enabled, false) and
        PhxMediaLibrary.Avif.convertible?(media.mime_type) and PhxMediaLibrary.Avif.supported?()

    avif = (media.custom_properties || %{})["avif"]
    if expected? and avif not in present, do: :missing_avif
  end

  defp avif_issue(_media, _present, false), do: nil

  defp placeholder_issue(media, true = _source?) do
    if Media.image_source?(media) and
         Model.placeholder(media, media.collection_name) != false do
      case get_in(media.responsive_images || %{}, ["original", "placeholder"]) do
        nil -> :missing_placeholder
        %{"data_uri" => data_uri} when is_binary(data_uri) -> outdated_placeholder(data_uri)
        _color_or_none -> nil
      end
    end
  end

  defp placeholder_issue(_media, false), do: nil

  # Only when BlurHash is on (it needs the :image library).
  defp blurhash_issue(media, true = _source?) do
    if image?(media) and Config.blurhash_enabled?() and
         not is_binary((media.responsive_images || %{})["blurhash"]),
       do: :missing_blurhash
  end

  defp blurhash_issue(_media, false), do: nil

  # Placeholders from 0.8 are JPEGs carrying the photo's metadata; a WebP
  # one with alpha was made from an image with transparency, which now
  # gets none. Both are read from the record, without opening the image.
  defp outdated_placeholder("data:image/webp;base64," <> data) do
    case Base.decode64(data) do
      {:ok, webp} -> if webp_alpha?(webp), do: :outdated_placeholder
      :error -> :outdated_placeholder
    end
  end

  defp outdated_placeholder(_jpeg_or_other), do: :outdated_placeholder

  # Extended format: the VP8X flags byte has an alpha bit (0x10).
  defp webp_alpha?(
         <<"RIFF", _::binary-size(4), "WEBP", "VP8X", _::binary-size(4), flags, _::binary>>
       ),
       do: Bitwise.band(flags, 0x10) != 0

  # Lossless: the alpha_is_used bit follows the 14-bit width and height.
  defp webp_alpha?(
         <<"RIFF", _::binary-size(4), "WEBP", "VP8L", _::binary-size(4), 0x2F, _, _, _, b4,
           _::binary>>
       ),
       do: Bitwise.band(b4, 0x10) != 0

  defp webp_alpha?(_lossy), do: false

  defp responsive_issue(media, present, true = _source?) do
    if image?(media) and Model.responsive?(media, media.collection_name) do
      paths = ResponsiveImages.paths(media, nil)

      if paths == [] or Enum.any?(paths, &(&1 not in present)), do: :missing_responsive
    end
  end

  defp responsive_issue(_media, _present, false), do: nil

  # Dimensions are only read with an image processor; without one (an app
  # without :image) no repair could add them.
  defp metadata_issue(media) do
    if image?(media) and PhxMediaLibrary.ImageProcessor.available?() and
         not Map.has_key?(media.metadata || %{}, "width"),
       do: :missing_metadata
  end

  defp name_issue(media) do
    unless Pipeline.named?(media, Model.file_naming(media, media.collection_name)),
      do: :needs_rename
  end

  # Skipped for an animated original, which stays.
  defp drop_issue(media, original?) do
    if original? and not match?({:skip, _}, Pipeline.drop_original(media, dry_run: true)),
      do: :original_not_dropped
  end

  defp image?(media), do: String.starts_with?(media.mime_type || "", "image/")
end
