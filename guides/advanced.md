# Advanced usage

This guide covers reordering, mix tasks, and testing strategies.

## Reordering media

Media items within a collection have an `order_column` that controls their
display order. PhxMediaLibrary provides two functions for managing order.

### Reorder by ID list

Set the exact order for all items in a collection by passing an ordered list of
IDs. This runs in a single database transaction:

```elixir
# Set explicit order: id3 first, id1 second, id2 third
{:ok, count} = PhxMediaLibrary.reorder(post, :images, [id3, id1, id2])
```

IDs not present in the collection are silently ignored. Items whose IDs are not
in the provided list keep their current order but are shifted after the
explicitly ordered items.

### Set one item's position

Put one media item at a 1-based position within its collection:

```elixir
{:ok, updated_media} = PhxMediaLibrary.set_position(media, 1)   # first
{:ok, updated_media} = PhxMediaLibrary.set_position(media, 3)   # third
```

The position is clamped to the valid range. Passing a position larger than the
collection size moves the item to the end.

### Drag-and-drop reordering

A common pattern for LiveView drag-and-drop:

```elixir
def handle_event("reorder", %{"ids" => ordered_ids}, socket) do
  case PhxMediaLibrary.reorder(socket.assigns.post, :images, ordered_ids) do
    {:ok, _count} ->
      {:noreply, stream_existing_media(socket, :media, socket.assigns.post, :images)}

    {:error, reason} ->
      {:noreply, put_flash(socket, :error, "Reorder failed: #{inspect(reason)}")}
  end
end
```

## Deleting media

```elixir
# Delete a single media item (removes files from storage too)
PhxMediaLibrary.delete(media)

# Clear all media in a collection (rows are deleted in batches)
{:ok, count} = PhxMediaLibrary.clear_collection(post, :images)

# Clear all media for a model (batch-optimized)
{:ok, count} = PhxMediaLibrary.clear_media(post)
```

Both `clear_collection/2` and `clear_media/1` read the items from the database,
delete their files from storage, then remove those records with one `DELETE`
query per 1,000 items (avoiding N+1).

## Importing many media

`import_media/2` loads thousands of files at once: a migration from
another system, a catalogue, a backfill. It takes a list or a stream of
entries, across any records and collections:

```elixir
{:ok, %{inserted: inserted, failed: failed}} =
  products
  |> Stream.map(&%{model: &1, collection: :images, source: {:url, &1.image_url}})
  |> PhxMediaLibrary.import_media(max_concurrency: 8)

for {entry, reason} <- failed, do: Logger.warning("not imported: #{inspect(entry.source)}: #{inspect(reason)}")
```

Each file is checked like an upload (type, size, pixels, dimensions) and
stored, several at a time. The rows are written with `insert_all` in
batches of 1,000 (`batch_size:`), and everything derived (WebP, AVIF,
variants, conversions, placeholders) is made afterwards by one background
job per row, which writes its row once. Only a video's poster is made with the
import, one FFmpeg run per video. Imported media reads `:queued`
in `Media.processing_status/1` until its job ran. Entries take the
sources of `add/2`, plus `filename:`, `custom_properties:` and `disk:`.
A failed entry is returned with its error and leaves no files; the import
goes on. Collection limits hold, the last entries winning. Originals are
kept even under WebP `keep_original: false`; run
`mix phx_media_library.doctor --drop-originals` once the jobs are done.

## Copying and moving media

```elixir
# A new record on another post, with its own files
{:ok, copy} = PhxMediaLibrary.copy_media(media, other_post, :images)

# The same record (same id), now on another post or collection
{:ok, moved} = PhxMediaLibrary.move_media(media, other_post, :gallery)
{:ok, moved} = PhxMediaLibrary.move_media(media, post, :archive, disk: :s3)
```

Both add the original again, as an upload would: the target collection's
accepted types, size, pixel and dimension limits, file naming, disk,
formats and conversions apply, and its derivatives are made again
(conversions in the background). Your `custom_properties` carry over. A
copy or move the target refuses returns the upload's error, such as
`{:error, {:invalid_mime_type, ...}}`, and changes nothing. A move keeps
the record's `id` but gets a new `uuid`, so its URLs change; its old files
are deleted once the record is updated.

## Mix tasks

### Install

Generate the `media` table migration with all required fields:

```bash
mix phx_media_library.install
```

### Check and repair: the doctor

`mix phx_media_library.doctor` checks every media item and repairs what it
can. Without flags it only reports. Repairs show their plan and ask before
running (`--yes` skips the question, `--dry-run` only shows the plan).

The same checks and repairs are plain functions in `PhxMediaLibrary.Doctor`,
for code that runs without Mix (a scheduled job, an admin page):

```elixir
{:ok, report} = PhxMediaLibrary.Doctor.check(model: "products")
{:ok, %{done: done, failed: 0}} = PhxMediaLibrary.Doctor.repair(repairs: [:missing_placeholder])
```

In a release there is no `mix`. `mix phx_media_library.gen.release`
generates `rel/overlays/bin/media_doctor`, which takes the same flags:

```bash
mix phx_media_library.gen.release       # once, in your project
bin/media_doctor --regenerate --yes     # in the release
```

```bash
mix phx_media_library.doctor                       # report
mix phx_media_library.doctor --regenerate          # missing conversions, WebP, AVIF, variants, placeholders, video posters
mix phx_media_library.doctor --reextract           # missing metadata (dimensions, EXIF)
mix phx_media_library.doctor --rename              # move files to their collection's file_naming (URLs change)
mix phx_media_library.doctor --drop-originals      # where WebP keep_original: false
mix phx_media_library.doctor --fix                 # delete records with no files left
mix phx_media_library.doctor --deep                # also verify checksums
mix phx_media_library.doctor --id <uuid> --regenerate
```

After changing settings, `--rebuild` regenerates derivatives and metadata
that already exist, all or
`--only metadata,conversions,webp,avif,responsive,placeholders`
(`--conversion thumb` for one conversion). `--only videos` reads the metadata
of videos and makes their posters again, `--only conversions_disk` moves
conversions to the disk now set for them, and `--only originals` removes from
stored originals what `strip_metadata:` says, which can't be undone; a plain
`--rebuild` does none of the three. Narrow any run with `--model`,
`--collection` or `--disk`. `--strict` exits with status 1 when it finds
errors, for scheduled jobs.

### The doctor on a schedule

The library can run the doctor once a day by itself, set up from config
alone:

```elixir
config :phx_media_library, :doctor_schedule,
  enabled: true,
  at: ~T[03:00:00],                                       # UTC
  repair: [:missing_placeholder, :missing_conversions]   # default [], report only
```

Each run logs a line with the counts and emits the doctor's telemetry
events (`[:phx_media_library, :doctor, :check]` and `:repair`), which you
can alert on. With Oban as a dependency the run is an Oban job in the
`:default` queue (`oban: [name: Oban, queue: :media]` to change it); else
a process in the library takes a Postgres advisory lock, so one node runs
it. Repairs that change URLs or delete things (`:needs_rename`,
`:no_files`, `:original_not_dropped`) are refused on a schedule. See
`PhxMediaLibrary.Doctor.Schedule` for every option.

The doctor replaced `regenerate`, `regenerate_webp`,
`regenerate_responsive` and `drop_originals`, which were removed in 0.10.

### Clean orphaned files

Remove files from storage that no longer have a database record, and
records whose files are gone. It works on local disks; use the doctor
elsewhere.

```bash
# Dry run: see what would be deleted
mix phx_media_library.clean

# Actually delete
mix phx_media_library.clean --force

# Only files, or only records
mix phx_media_library.clean --files-only
mix phx_media_library.clean --records-only
```

### Generate custom migration

Add custom fields to the media table:

```bash
mix phx_media_library.gen.migration add_blurhash_field
```

## SQLite

The library runs on SQLite through `ecto_sqlite3` as it does on Postgres;
its whole test suite runs on both. SQLite has one writer at a time, and
every upload and background job writes the media row, so give writers
room to wait:

```elixir
config :my_app, MyApp.Repo,
  database: "my_app.db",
  journal_mode: :wal,
  busy_timeout: 5_000
```

What differs from Postgres:

- **Oban** needs its Lite engine on SQLite, and a notifier that doesn't
  use Postgres: `engine: Oban.Engines.Lite, notifier: Oban.Notifiers.PG`.
- **The scheduled doctor** runs without the advisory lock it takes on
  Postgres: a SQLite database belongs to one node.
- **`import_media/2`** sends at most 1,365 rows per insert, SQLite's
  parameter limit.
- **The 0.10 upgrade migration** marks existing media done with an
  `UPDATE`, since SQLite can't add and drop a default as Postgres does;
  `--indexes` runs without `CONCURRENTLY`.

## Busy media tables

Every upload's background job updates its row, and each update leaves a
dead row for autovacuum to clear. By default autovacuum starts when 20%
of a table is dead rows: on a million-row media table that is 200,000
dead rows, which 100 uploads a second reach in about 17 minutes, while
the table and its indexes grow (`docs/ideas/db-performance.md` measured
the heap 21% and the indexes 40% larger in 12.5 minutes). For a media
table that takes many uploads, start autovacuum sooner:

```elixir
defmodule MyApp.Repo.Migrations.TuneMediaAutovacuum do
  use Ecto.Migration

  def up do
    execute "ALTER TABLE media SET (autovacuum_vacuum_scale_factor = 0.02, autovacuum_analyze_scale_factor = 0.02)"
  end

  def down do
    execute "ALTER TABLE media RESET (autovacuum_vacuum_scale_factor, autovacuum_analyze_scale_factor)"
  end
end
```

2% of a million rows is 20,000 dead rows. Tables that take few uploads
don't need it.

## Oban setup for async conversions

By default, PhxMediaLibrary uses `Task.Supervisor` for background conversion
processing. This is fine for development but doesn't survive restarts or
support retries. For production, use the Oban adapter.

An upload inside your own `Repo.transaction/2` is processed after the commit
with either. The task waits up to a minute for it, then gives up and logs a
warning; an Oban job is committed with the media, so it has no limit.

### 1. Add Oban to your dependencies

```elixir
# mix.exs
{:oban, "~> 2.18"}
```

### 2. Configure Oban with a `:media` queue

```elixir
# config/config.exs
config :my_app, Oban,
  repo: MyApp.Repo,
  queues: [default: 10, media: 10]
```

Adjust concurrency based on your server capacity:

```elixir
# Low-traffic app
queues: [media: 5]

# High-traffic app with beefy servers
queues: [media: 20]
```

### 3. Tell PhxMediaLibrary to use the Oban adapter

```elixir
# config/config.exs
config :phx_media_library,
  async_processor: PhxMediaLibrary.AsyncProcessor.Oban
```

### 4. Start Oban in your supervision tree

```elixir
# lib/my_app/application.ex
children = [
  MyApp.Repo,
  {Oban, Application.fetch_env!(:my_app, Oban)},
  # ...
]
```

### How it works

When an image is uploaded (or any file to a collection with conversions),
PhxMediaLibrary enqueues an Oban job with the media ID, conversion names,
and the `mediable_type`. Images enqueue a job even without conversions,
for their placeholder. The `PhxMediaLibrary.Workers.ProcessConversions`
worker then:

1. Looks up the media record from the database
2. Discovers the originating Ecto schema module from the `mediable_type`
3. Retrieves the full `Conversion` definitions (width, height, quality, fit, etc.)
4. Processes each conversion and updates the media record
5. Makes the placeholders of the image and its new conversions

### Retry behaviour

The worker is configured with `max_attempts: 3`. Failed jobs use Oban's default
exponential backoff. You can monitor failed jobs via `Oban.Web` or your own
telemetry handlers.

### Synchronous processing

If you need conversions to complete immediately (e.g. generating a thumbnail
before returning a response), call `process_sync/2` directly:

```elixir
PhxMediaLibrary.AsyncProcessor.Oban.process_sync(media, conversions)
```

## Testing

### In-memory storage

For tests, use the in-memory storage adapter to avoid filesystem side effects:

```elixir
# config/test.exs
config :phx_media_library,
  repo: MyApp.Repo,
  disks: [
    local: [
      adapter: PhxMediaLibrary.Storage.Memory
    ]
  ]
```

Start the memory storage agent in your `test_helper.exs`:

```elixir
{:ok, _} = PhxMediaLibrary.Storage.Memory.start_link()
```

### Test fixtures

Create test fixture files in `test/support/fixtures/` and use them in your
tests:

```elixir
defmodule MyApp.MediaFixtures do
  @fixtures_path Path.join([__DIR__, "..", "support", "fixtures"])

  def fixture_path(filename), do: Path.join(@fixtures_path, filename)

  def sample_image, do: fixture_path("sample.jpg")
  def sample_pdf, do: fixture_path("sample.pdf")
end
```

### Testing media addition

```elixir
defmodule MyApp.PostMediaTest do
  use MyApp.DataCase

  alias PhxMediaLibrary

  test "adds an image to a post" do
    post = insert(:post)

    assert {:ok, media} =
             post
             |> PhxMediaLibrary.add(fixture_path("sample.jpg"))
             |> PhxMediaLibrary.to_collection(:images)

    assert media.collection_name == "images"
    assert media.mime_type == "image/jpeg"
    assert media.size > 0
  end

  # Post declares `collection :uploads, max_size: 10_000_000`.
  test "rejects files exceeding max_size" do
    post = insert(:post)

    assert {:error, {:file_too_large, _actual, _max}} =
             post
             |> PhxMediaLibrary.add(fixture_path("large_file.bin"))
             |> PhxMediaLibrary.to_collection(:uploads)
  end

  test "rejects invalid MIME types" do
    post = insert(:post)

    assert {:error, :invalid_mime_type} =
             post
             |> PhxMediaLibrary.add(fixture_path("sample.exe"))
             |> PhxMediaLibrary.to_collection(:images)
  end
end
```

### Testing with telemetry

Attach telemetry handlers in tests to verify events are emitted:

```elixir
test "emits telemetry on media add" do
  ref = make_ref()
  test_pid = self()

  :telemetry.attach(
    "test-#{inspect(ref)}",
    [:phx_media_library, :add, :stop],
    fn _event, measurements, metadata, _config ->
      send(test_pid, {:telemetry, measurements, metadata})
    end,
    nil
  )

  post = insert(:post)

  {:ok, _media} =
    post
    |> PhxMediaLibrary.add(fixture_path("sample.jpg"))
    |> PhxMediaLibrary.to_collection(:images)

  assert_receive {:telemetry, %{duration: duration}, %{collection: :images}}
  assert duration > 0

  :telemetry.detach("test-#{inspect(ref)}")
end
```

### Temporary directory pattern

For tests that need real files on disk, use the `tmp_dir` ExUnit tag:

```elixir
@tag :tmp_dir
test "stores file to disk", %{tmp_dir: tmp_dir} do
  # Configure storage to use the temp directory
  # Files are automatically cleaned up after the test
end
```
