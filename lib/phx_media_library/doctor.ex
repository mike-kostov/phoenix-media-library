defmodule PhxMediaLibrary.Doctor do
  @moduledoc """
  Checks the health of stored media and repairs what it can, as plain
  functions: from a scheduled job, an admin page, a release command
  (`mix phx_media_library.gen.release`) or the
  `mix phx_media_library.doctor` task, which only adds flags, output and a
  confirmation prompt on top.

      {:ok, report} = PhxMediaLibrary.Doctor.check(model: "products")
      report.counts   #=> %{missing_conversions: 3, missing_placeholder: 12}
      report.errors   #=> 0

      {:ok, %{done: 15, failed: 0}} =
        PhxMediaLibrary.Doctor.repair(repairs: [:missing_conversions, :missing_placeholder])

  Media is read in batches (`:batch_size`, default 500), so large tables
  don't load into memory at once; `:pause` (milliseconds) waits between
  batches to spare the database. Each run emits a telemetry event with its
  counts: `[:phx_media_library, :doctor, :check]` and
  `[:phx_media_library, :doctor, :repair]`.

  The checks of one media item are `PhxMediaLibrary.Health`'s.
  """

  import Ecto.Query

  alias PhxMediaLibrary.{Config, Health, LocalSource, Media, Pipeline, StorageWrapper, Telemetry}

  @typedoc "An issue kind, as in `PhxMediaLibrary.Health`."
  @type kind :: atom()

  @typedoc """
  The result of `check/1`:

  - `:checked`: media items checked
  - `:images`: of those, images
  - `:rebuild`: per target given as `:rebuild`, how many media items it applies to
  - `:counts`: media items per issue kind
  - `:examples`: up to five per kind, `%{id, mediable_type, collection_name, file_name, detail}`
  - `:orphans`: media of deleted parent records, per type (`nil` when not checked)
  - `:unknown_types`: mediable types with no model to check orphans against
  - `:backlog`: soft-deleted media older than 30 days (`nil` when soft deletes are off or not checked)
  - `:errors`: kinds of error found (no files, lost originals, checksum mismatches, orphans)
  """
  @type report :: %{
          checked: non_neg_integer(),
          images: non_neg_integer(),
          rebuild: %{atom() => pos_integer()},
          counts: %{kind() => pos_integer()},
          examples: %{kind() => [map()]},
          orphans: %{String.t() => [term()]} | nil,
          unknown_types: [String.t()],
          backlog: non_neg_integer() | nil,
          errors: non_neg_integer()
        }

  # The order repairs run in: metadata and names first, derivatives next,
  # deleting the original and records last.
  @repair_order [
    :missing_metadata,
    :needs_rename,
    :missing_poster,
    :missing_webp,
    :missing_avif,
    :missing_conversions,
    :missing_responsive,
    :missing_placeholder,
    :outdated_placeholder,
    :missing_blurhash,
    :original_not_dropped,
    :no_files
  ]

  # Metadata first: placeholders are compared with its dimensions.
  @image_targets [:metadata, :webp, :avif, :conversions, :responsive, :placeholders]

  # The poster first: the others are made from it. Metadata is part of :videos,
  # as it may download the file.
  @video_targets [:videos, :conversions, :responsive, :placeholders]
  @rebuild_targets @image_targets ++ [:originals, :videos, :conversions_disk]

  @examples 5
  @nothing_checked %{
    checked: 0,
    images: 0,
    rebuild: %{},
    counts: %{},
    examples: %{}
  }

  @doc """
  Check media and return a report.

  ## Options

  - `:id`: only this media item
  - `:model`: only this mediable type (`"products"`) or model module name
  - `:collection`, `:disk`: only this collection or disk
  - `:deep`: also verify checksums (reads every file)
  - `:files`: run the per-media checks (default `true`)
  - `:orphans`: check for media of deleted parents (default `true`, `false` with `:id`)
  - `:backlog`: count the soft-delete backlog (default `true`, `false` with `:id`)
  - `:rebuild`: targets of `repair/1`, to count the media they apply to
  - `:batch_size`, `:pause`: see the module docs

  Returns `{:error, {:invalid_id, id}}` or `{:error, {:not_found, id}}` for
  a bad `:id`.

  ## Examples

      {:ok, report} = PhxMediaLibrary.Doctor.check(collection: "images", deep: true)

  """
  @spec check(keyword()) :: {:ok, report()} | {:error, term()}
  def check(opts \\ []) do
    with {:ok, query} <- media_query(opts) do
      single? = opts[:id] != nil

      files =
        if Keyword.get(opts, :files, true),
          do: check_files(query, opts),
          else: @nothing_checked

      {orphans, unknown} =
        if Keyword.get(opts, :orphans, not single?), do: check_orphans(), else: {nil, []}

      backlog = if Keyword.get(opts, :backlog, not single?), do: check_backlog()

      report =
        Map.merge(files, %{
          orphans: orphans,
          unknown_types: unknown,
          backlog: backlog,
          errors: errors(files.counts, orphans)
        })

      Telemetry.event(
        [:phx_media_library, :doctor, :check],
        %{
          checked: report.checked,
          errors: report.errors,
          issues: Enum.sum(Map.values(report.counts))
        },
        %{counts: report.counts, orphans: orphans, backlog: backlog}
      )

      {:ok, report}
    end
  end

  @doc """
  Repair media: the issues listed in `:repairs`, and the derivatives listed
  in `:rebuild` even when present. Media is checked again as it is
  repaired, in batches.

  ## Options

  - `:repairs`: issue kinds to repair, e.g. `[:missing_conversions, :missing_placeholder]`
  - `:rebuild`: derivatives to regenerate for every image: `:webp`, `:avif`,
    `:conversions`, `:responsive`, `:placeholders`; and `:metadata`, to
    extract again what was extracted before. `:originals` removes from the
    stored originals what `strip_metadata:` says, which can't be undone (see
    `PhxMediaLibrary.Pipeline.strip_original/2`). `:conversions_disk` moves
    conversions to the disk now set for them (see
    `PhxMediaLibrary.Pipeline.move_conversions/2`). `:videos` extracts the
    metadata of videos, also of those added without it, and makes their
    posters, before anything else is made from them: it needs FFmpeg, and reads
    each file whole into memory on storage without local files (S3)
  - `:conversions`: with `:rebuild` of `:conversions`, only these names
  - the filters and batching options of `check/1`

  Returns `{:ok, %{done: n, failed: n, failures: [%{id, step, reason}]}}`
  (up to five failures).

  ## Examples

      {:ok, %{failed: 0}} = PhxMediaLibrary.Doctor.repair(repairs: [:missing_placeholder])
      {:ok, _} = PhxMediaLibrary.Doctor.repair(rebuild: [:webp], collection: "photos")

  """
  @spec repair(keyword()) :: {:ok, map()} | {:error, term()}
  def repair(opts \\ []) do
    repairs = Keyword.get(opts, :repairs, [])
    rebuild = Keyword.get(opts, :rebuild, [])

    with :ok <- valid_rebuild(rebuild),
         {:ok, query} <- media_query(opts) do
      totals =
        query
        |> batches(opts)
        |> Enum.reduce(%{done: 0, failed: 0, failures: []}, fn media, totals ->
          steps = repair_steps(media, repairs, opts) ++ rebuild_steps(media, rebuild, opts)
          run_steps(media, steps, totals)
        end)
        |> Map.update!(:failures, &Enum.reverse/1)

      Telemetry.event(
        [:phx_media_library, :doctor, :repair],
        %{done: totals.done, failed: totals.failed},
        %{repairs: repairs, rebuild: rebuild}
      )

      {:ok, totals}
    end
  end

  @doc """
  The issue kinds `repair/1` can repair, in the order it runs them.

  ## Examples

      iex> :missing_conversions in PhxMediaLibrary.Doctor.repairable()
      true

  """
  @spec repairable() :: [kind()]
  def repairable, do: @repair_order

  @doc """
  Storage statistics: count and sizes per mediable type and collection, and
  per disk.

  ## Options

  - `:include_trashed`: count soft-deleted media too
  - `:collection`, `:type`: only this collection or mediable type

  ## Examples

      {:ok, %{collections: rows, disks: disks}} = PhxMediaLibrary.Doctor.stats(type: "products")
      hd(rows)  #=> %{mediable_type: "products", collection_name: "images", count: 120, total_size: 48_000_000, avg_size: 400_000}

  """
  @spec stats(keyword()) :: {:ok, %{collections: [map()], disks: [map()]}}
  def stats(opts \\ []) do
    base =
      from(m in Media)
      |> stats_trashed(opts[:include_trashed])
      |> stats_filter(:collection_name, opts[:collection])
      |> stats_filter(:mediable_type, opts[:type])

    collections =
      base
      |> group_by([m], [m.mediable_type, m.collection_name])
      |> select([m], %{
        mediable_type: m.mediable_type,
        collection_name: m.collection_name,
        count: count(m.id),
        total_size: sum(m.size),
        avg_size: avg(m.size)
      })
      |> order_by([m], asc: m.mediable_type, asc: m.collection_name)
      |> Config.repo().all()

    disks =
      base
      |> group_by([m], m.disk)
      |> select([m], %{disk: m.disk, count: count(m.id), total_size: sum(m.size)})
      |> order_by([m], asc: m.disk)
      |> Config.repo().all()

    {:ok, %{collections: collections, disks: disks}}
  end

  defp stats_trashed(query, true), do: query

  defp stats_trashed(query, _include?) do
    if Media.soft_deletes_enabled?(), do: where(query, [m], is_nil(m.deleted_at)), else: query
  end

  defp stats_filter(query, _field, nil), do: query
  defp stats_filter(query, field, value), do: where(query, [m], field(m, ^field) == ^value)

  @doc """
  Permanently delete soft-deleted media, files included, in batches.

  ## Options

  - `:days`: only media deleted more than this many days ago (default 30)
  - `:all`: every soft-deleted media item, whatever its age
  - `:dry_run`: count and list (up to 50), delete nothing
  - `:batch_size`: see the module docs

  Returns `{:ok, %{count: n, examples: [media]}}` for a dry run, else
  `{:ok, %{count: n, purged: n, files_failed: n}}`.

  ## Examples

      {:ok, %{count: 12}} = PhxMediaLibrary.Doctor.purge_deleted(days: 7, dry_run: true)
      {:ok, %{purged: 12}} = PhxMediaLibrary.Doctor.purge_deleted(days: 7)

  """
  @spec purge_deleted(keyword()) :: {:ok, map()}
  def purge_deleted(opts \\ []) do
    query = trashed_query(opts)
    count = Config.repo().aggregate(query, :count)

    if opts[:dry_run] do
      examples = query |> order_by([m], asc: m.deleted_at) |> limit(50) |> Config.repo().all()
      {:ok, %{count: count, examples: examples}}
    else
      {purged, failed} =
        query
        |> batches(opts)
        |> Enum.reduce({0, 0}, fn media, {purged, failed} ->
          files_ok? = delete_files_safely(media)
          Config.repo().delete!(media)
          {purged + 1, if(files_ok?, do: failed, else: failed + 1)}
        end)

      {:ok, %{count: count, purged: purged, files_failed: failed}}
    end
  end

  defp trashed_query(opts) do
    query = from(m in Media, where: not is_nil(m.deleted_at))

    if opts[:all] do
      query
    else
      days = Keyword.get(opts, :days, 30)
      cutoff = DateTime.utc_now() |> DateTime.add(-days, :day) |> DateTime.truncate(:second)
      where(query, [m], m.deleted_at < ^cutoff)
    end
  end

  defp delete_files_safely(media) do
    Media.delete_files(media)
    true
  rescue
    _ -> false
  end

  @doc """
  Find files in storage that no media owns, and media none of whose files
  exist, per disk; with `force: true`, delete them. Files are listed on
  local disks only; records are checked on any disk, in batches.

  ## Options

  - `:disk`: only this disk (default: every configured disk)
  - `:files`, `:records`: check files, records (both default `true`)
  - `:force`: delete what was found (default: report only)

  Returns `{:ok, [%{disk: name, files: {:ok, [path]} | {:skipped, reason}, records: [media]}]}`,
  or `{:error, {:unknown_disk, name}}`.

  ## Examples

      {:ok, [%{disk: :local, files: {:ok, orphaned_files}}]} = PhxMediaLibrary.Doctor.clean(disk: "local")

  """
  @spec clean(keyword()) :: {:ok, [map()]} | {:error, term()}
  def clean(opts \\ []) do
    with {:ok, disks} <- clean_disks(opts[:disk]) do
      # All files before their owners: one uploaded in between is then not in
      # the list, instead of in it without an owner.
      files = Enum.map(disks, &stored_files(&1, Keyword.get(opts, :files, true)))
      owned = if Enum.any?(files, &match?({:ok, _}, &1)), do: owned_locally()

      {:ok, Enum.zip_with(disks, files, &clean_disk(&1, orphaned_files(&1, &2, owned), opts))}
    end
  end

  defp clean_disk(disk, files, opts) do
    records = if Keyword.get(opts, :records, true), do: orphaned_records(disk, opts), else: []
    if opts[:force], do: delete_orphans(disk, files, records)
    %{disk: disk, files: files, records: records}
  end

  defp clean_disks(nil),
    do: {:ok, :phx_media_library |> Application.get_env(:disks, []) |> Keyword.keys()}

  defp clean_disks(name) do
    case Enum.find(
           Keyword.keys(Application.get_env(:phx_media_library, :disks, [])),
           &(to_string(&1) == to_string(name))
         ) do
      nil -> {:error, {:unknown_disk, name}}
      disk -> {:ok, [disk]}
    end
  end

  defp stored_files(_disk, false), do: {:skipped, :not_requested}

  defp stored_files(disk, true) do
    case local_root(disk) do
      {:ok, root} ->
        if File.dir?(root), do: {:ok, files_in(root)}, else: {:skipped, {:no_root, root}}

      {:error, adapter} ->
        {:skipped, {:unsupported_adapter, adapter}}
    end
  end

  defp files_in(root),
    do: root |> Path.join("**/*") |> Path.wildcard() |> Enum.filter(&File.regular?/1)

  defp orphaned_files(disk, {:ok, files}, owned) do
    {:ok, root} = local_root(disk)

    {:ok,
     files
     |> Enum.reject(fn file -> Enum.any?(names(file), &(&1 in owned)) end)
     |> Enum.map(&Path.relative_to(&1, root))
     |> Enum.sort()}
  end

  defp orphaned_files(_disk, skipped, _owned), do: skipped

  defp local_root(disk) do
    config = Config.disk_config(disk)

    case {config[:adapter], config[:root]} do
      {PhxMediaLibrary.Storage.Disk, root} when is_binary(root) -> {:ok, root}
      {adapter, _root} -> {:error, adapter}
    end
  end

  # Where every file any media owns is on this machine. Two disks can have the
  # same root, or one inside the other's, so a disk's files aren't only those
  # of its own media.
  defp owned_locally do
    {:ok, disks} = clean_disks(nil)
    roots = for disk <- disks, {:ok, root} <- [local_root(disk)], into: %{}, do: {"#{disk}", root}

    if roots == %{},
      do: MapSet.new(),
      else:
        for(
          media <- batches(Media, []),
          {disk, path} <- Media.owned_files(media),
          root = roots[disk],
          name <- root |> Path.join(path) |> names(),
          into: MapSet.new(),
          do: name
        )
  end

  # A file is owned by its path, or as the same file under another path: one
  # root can be a symlink to another. The path alone is still right after a job
  # has replaced the file. Some file systems have no inodes.
  defp names(path) do
    case File.stat(path) do
      {:ok, %{inode: inode, major_device: device}} when inode != 0 ->
        [Path.expand(path), {device, inode}]

      _missing_or_unknown ->
        [Path.expand(path)]
    end
  end

  # A record is orphaned only when none of its files exist: WebP-only media
  # (keep_original: false) has no original.
  defp orphaned_records(disk, opts) do
    from(m in Media, where: m.disk == ^to_string(disk))
    |> batches(opts)
    |> Enum.reject(fn media ->
      Enum.any?(Media.owned_files(media), fn {disk, path} ->
        disk |> Config.storage_adapter() |> StorageWrapper.exists?(path)
      end)
    end)
  end

  defp delete_orphans(disk, files, records) do
    with {:ok, paths} <- files do
      root = Config.disk_config(disk)[:root]
      Enum.each(paths, &File.rm(Path.join(root, &1)))
    end

    Enum.each(records, fn media -> Config.repo().delete!(media) end)
  end

  # -- Loading ---------------------------------------------------------------

  defp media_query(opts) do
    base = from(m in Media) |> Media.exclude_trashed()

    Enum.reduce_while([:id, :model, :collection, :disk], {:ok, base}, fn key, {:ok, query} ->
      case filter(query, key, opts[key]) do
        {:ok, query} -> {:cont, {:ok, query}}
        error -> {:halt, error}
      end
    end)
    |> require_found(opts[:id])
  end

  defp filter(query, _key, nil), do: {:ok, query}

  defp filter(query, :id, id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, where(query, [m], m.id == ^uuid)}
      :error -> {:error, {:invalid_id, id}}
    end
  end

  defp filter(query, :model, model),
    do: {:ok, where(query, [m], m.mediable_type == ^mediable_type(model))}

  defp filter(query, :collection, name),
    do: {:ok, where(query, [m], m.collection_name == ^to_string(name))}

  defp filter(query, :disk, disk), do: {:ok, where(query, [m], m.disk == ^to_string(disk))}

  defp require_found({:ok, query} = ok, id) when is_binary(id) do
    if Config.repo().exists?(query), do: ok, else: {:error, {:not_found, id}}
  end

  defp require_found(result, _id), do: result

  # "products" or "MyApp.Catalog.Product".
  defp mediable_type(model) when is_atom(model),
    do: PhxMediaLibrary.Model.mediable_type(struct(model))

  defp mediable_type(model) do
    if model =~ ~r/^[A-Z]/ do
      module = Module.concat([model])
      Code.ensure_loaded(module)
      PhxMediaLibrary.Model.mediable_type(struct(module))
    else
      model
    end
  end

  # Keyset pagination on the primary key: each batch is its own short
  # query, so memory stays flat and no transaction stays open.
  defp batches(query, opts) do
    size = Keyword.get(opts, :batch_size, 500)
    pause = Keyword.get(opts, :pause, 0)

    :start
    |> Stream.unfold(&next_batch(query, size, pause, &1))
    |> Stream.flat_map(& &1)
  end

  defp next_batch(_query, _size, _pause, :done), do: nil

  defp next_batch(query, size, pause, after_id) do
    page = query |> after_id(after_id) |> order_by([m], asc: m.id) |> limit(^size)

    case Config.repo().all(page) do
      [] ->
        nil

      media when length(media) < size ->
        {media, :done}

      media ->
        if pause > 0, do: Process.sleep(pause)
        {media, List.last(media).id}
    end
  end

  defp after_id(query, :start), do: query
  defp after_id(query, id), do: where(query, [m], m.id > ^id)

  # -- Checking --------------------------------------------------------------

  defp check_files(query, opts) do
    query
    |> batches(opts)
    |> Enum.reduce(@nothing_checked, fn media, acc ->
      issues = Health.check(media, deep: opts[:deep] == true)

      acc
      |> Map.update!(:checked, &(&1 + 1))
      |> Map.update!(:images, &if(image?(media), do: &1 + 1, else: &1))
      |> Map.update!(:rebuild, &count_rebuild(&1, media, Keyword.get(opts, :rebuild, [])))
      |> add_issues(media, issues)
    end)
    |> Map.update!(:examples, fn examples ->
      Map.new(examples, fn {k, v} -> {k, Enum.reverse(v)} end)
    end)
  end

  defp count_rebuild(counts, media, rebuild) do
    for {:rebuild, what, _} <- rebuild_steps(media, rebuild, []),
        reduce: counts,
        do: (counts -> Map.update(counts, what, 1, &(&1 + 1)))
  end

  defp add_issues(acc, media, issues) do
    Enum.reduce(issues, acc, fn issue, acc ->
      kind = kind(issue)

      acc
      |> update_in([:counts, kind], &((&1 || 0) + 1))
      |> update_in([:examples, kind], &add_example(&1 || [], example(media, issue)))
    end)
  end

  defp add_example(examples, example) when length(examples) < @examples, do: [example | examples]
  defp add_example(examples, _example), do: examples

  defp example(media, issue) do
    %{
      id: media.id,
      mediable_type: media.mediable_type,
      collection_name: media.collection_name,
      file_name: media.file_name,
      detail: detail(issue)
    }
  end

  defp detail({_kind, detail}), do: detail
  defp detail(_kind), do: nil

  defp check_orphans do
    %{orphans: orphans, unknown_types: unknown} = Health.orphaned_parents()
    {orphans, unknown}
  end

  defp check_backlog do
    if Media.soft_deletes_enabled?() do
      cutoff = DateTime.utc_now() |> DateTime.add(-30, :day) |> DateTime.truncate(:second)
      query = from(m in Media, where: not is_nil(m.deleted_at) and m.deleted_at < ^cutoff)
      Config.repo().aggregate(query, :count)
    end
  end

  defp errors(counts, orphans) do
    file_errors = counts |> Map.keys() |> Enum.count(&Health.error?/1)
    file_errors + if(orphans in [nil, %{}], do: 0, else: 1)
  end

  # -- Repairing -------------------------------------------------------------

  defp valid_rebuild(rebuild) do
    case Enum.reject(rebuild, &(&1 in @rebuild_targets)) do
      [] -> :ok
      [bad | _] -> {:error, {:invalid_rebuild, bad}}
    end
  end

  defp repair_steps(_media, [], _opts), do: []

  defp repair_steps(media, repairs, opts) do
    media
    |> Health.check(deep: opts[:deep] == true)
    |> Enum.filter(&(kind(&1) in repairs))
    |> Enum.sort_by(&Enum.find_index(@repair_order, fn kind -> kind == kind(&1) end))
  end

  defp rebuild_steps(_media, [], _opts), do: []

  defp rebuild_steps(media, rebuild, opts) do
    targets =
      cond do
        Media.video?(media) -> video_targets(media, rebuild)
        Media.image_source?(media) -> @image_targets
        true -> []
      end

    # Cleaned without an image processor.
    targets = if image?(media), do: targets ++ [:originals], else: targets

    targets =
      if :conversions in targets and Pipeline.moves_conversions?(media),
        do: [:conversions_disk | targets],
        else: targets

    conversions = Keyword.get(opts, :conversions, [])
    for what <- targets, what in rebuild, do: {:rebuild, what, conversions}
  end

  # Without a poster there is nothing to make the others from, unless :videos
  # makes it first.
  defp video_targets(media, rebuild),
    do: if(Media.image_source?(media) or :videos in rebuild, do: @video_targets, else: [])

  defp run_steps(_media, [], totals), do: totals

  # The media as it is now: its batch may have been read minutes ago.
  defp run_steps(media, steps, totals) do
    case Config.repo().reload(media) do
      nil -> totals
      media -> do_run_steps(media, steps, totals)
    end
  end

  defp do_run_steps(media, steps, totals) do
    {_media, totals} =
      Enum.reduce(steps, {media, totals}, fn step, {media, totals} ->
        case run_step(media, step) do
          {:ok, media} ->
            {media, %{totals | done: totals.done + 1}}

          {:error, reason} ->
            failure = %{id: media.id, step: step, reason: reason}
            failures = add_example(totals.failures, failure)
            {media, %{totals | failed: totals.failed + 1, failures: failures}}
        end
      end)

    totals
  end

  # Runs a step and returns the media to continue with (reloaded, since steps
  # update the record), or {:error, reason}.
  defp run_step(media, :no_files) do
    case Health.repair(media, :no_files) do
      :ok -> {:ok, media}
      error -> error
    end
  end

  defp run_step(media, {:rebuild, :conversions, only}),
    do: continue(media, Pipeline.conversions(media, only: only))

  # Media added without_metadata/1 stays without.
  defp run_step(%{metadata: %{"extracted_at" => _}} = media, {:rebuild, :metadata, _}),
    do: continue(media, Pipeline.metadata(media))

  defp run_step(media, {:rebuild, :metadata, _}), do: {:ok, media}

  # One fetch of the video for both.
  defp run_step(media, {:rebuild, :videos, _}) do
    if Config.video_processor().available?(),
      do: continue(media, LocalSource.with_path(media, nil, &rebuild_video(media, &1))),
      else: {:error, :ffmpeg_not_available}
  end

  defp run_step(media, {:rebuild, :originals, _}),
    do: continue(media, Pipeline.strip_original(media))

  defp run_step(media, {:rebuild, :conversions_disk, _}),
    do: continue(media, Pipeline.move_conversions(media))

  defp run_step(media, {:rebuild, :webp, _}), do: continue(media, Pipeline.webp(media))
  defp run_step(media, {:rebuild, :avif, _}), do: continue(media, Pipeline.avif(media))

  defp run_step(media, {:rebuild, :placeholders, _}),
    do: continue(media, Pipeline.placeholder(media))

  defp run_step(media, {:rebuild, :responsive, _}) do
    of = [nil | Map.keys(media.generated_conversions || %{})]
    continue(media, Pipeline.responsive(media, of: of))
  end

  defp run_step(media, issue), do: continue(media, Health.repair(media, issue))

  # The poster is made also when the metadata can't be read, as on upload.
  # Videos sent straight to storage have neither yet.
  defp rebuild_video(media, path) do
    {media, result} =
      case Pipeline.metadata(media, source: path) do
        {:ok, media} -> {media, :ok}
        error -> {media, error}
      end

    case Pipeline.poster(media, source: path) do
      {:error, _} = error -> error
      _made -> result
    end
  end

  defp continue(_media, {:error, _} = error), do: error
  defp continue(media, _ok_or_skip), do: {:ok, Config.repo().reload!(media)}

  defp kind({kind, _detail}), do: kind
  defp kind(kind), do: kind

  defp image?(media), do: String.starts_with?(media.mime_type || "", "image/")
end
