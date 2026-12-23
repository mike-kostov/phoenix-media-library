# Upgrading to 0.11

0.11 needs Elixir 1.20, `image` 1.3 if you use it, and a `collection` line
for every collection name your app uses. It also removes the metadata from
uploaded images, unless you tell it not to. There is no migration.

```elixir
{:phx_media_library, "~> 0.11"}
```

0.x releases change things without a deprecation period (ADR-027); every
such change is below.

## Required steps

### 1. Update Elixir

The minimum is Elixir 1.20, up from 1.15. Elixir 1.20 runs on Erlang/OTP 27
or later. Update your servers and build images too, not only your own
machine.

### 2. Update `image`

If your app has `:image`, change its requirement in `mix.exs`:

```elixir
{:image, "~> 1.3"}
```

Then fetch both together:

```bash
mix deps.update phx_media_library image
```

Conversions look the same as before. If your own code calls `Image`, read
its changelog, as 1.0 changed some functions.

### 3. Declare every collection

Adding a file to a collection the model doesn't declare now raises
`ArgumentError` (ADR-028). It was accepted without any limits, so a
misspelled name skipped the file type and size checks silently.

Find the names your app has used, with your media table's name:

```sql
SELECT mediable_type, collection_name, count(*)
FROM media
GROUP BY mediable_type, collection_name;
```

Every name you still add files to needs a line in its model, also in models
that declared no collections until now:

```elixir
media_collections do
  collection :images, max_files: 20
  collection :attachments
end
```

A collection without options has no limits, as before. Search your code too:
the query doesn't show names that have no media yet.

The compiler helps with part of this. It warns when a model declares no
collections, and when `has_media/1` or a conversion's `collections:` names
one it doesn't declare. It can't check the names you pass to
`to_collection/3`; those raise when a file is added. `allow_media_upload/3`
and `MediaLive` raise as soon as the page opens, so opening each upload page
once finds them. `import_media/2` reports the entry as failed.

Media already stored under an undeclared name can still be read, moved and
deleted. `MediaLive` can't show it, as it also uploads; `<.media_gallery>`
can.

### 4. Decide what uploaded images keep

JPEG, PNG, WebP, AVIF and HEIC uploads are now stored without their GPS
position, other EXIF, XMP, IPTC and comments (ADR-029). The picture looks the
same, in HDR too, and `metadata["exif"]` still has the camera and the date.
Most apps want this and have nothing to do.

If your users need the file exactly as they uploaded it, such as in an
archive for photographers, say so before you deploy, for the app or for one
collection:

```elixir
config :phx_media_library, strip_metadata: false

collection :archive, strip_metadata: false
```

The default is `[:gps, :exif, :editor_meta]`; a shorter list removes less
([Phone photos](collections-and-conversions.md#phone-photos-and-their-metadata)).

### 5. Check your body limits, if you update Plug

`mix hex.audit` will probably ask for Plug 1.21, which fixes a security
problem and lowers its default limits in `Plug.Parsers`:

| Body | Before | Plug 1.21 | Option |
|---|---|---|---|
| JSON | 8 MB | 1 MB | `:length` and `:max_parse_heap_size` of `:json` |
| Fields of a multipart form | 8 MB with the files | 1 MB | `:length` of `:multipart` |
| Files in a multipart form | 8 MB with the fields | 8 MB | `:file_length` of `:multipart` |

If your endpoint sets only `:length` for `:multipart`, it still limits files
too, and Plug warns. Set both:

```elixir
plug Plug.Parsers,
  parsers: [:urlencoded, {:multipart, length: 1_000_000, file_length: 20_000_000}, :json],
  pass: ["*/*"],
  json_decoder: Phoenix.json_library()
```

LiveView uploads, and so `MediaLive`, don't go through these limits.

## After upgrading

Run the audit in your app and update what it reports. If you store files on
S3, that includes `ex_aws` and `ex_aws_s3`:

```bash
mix hex.audit
```

The commands below are for a project with Mix. In a release, run them with
`bin/media_doctor` and `--yes`
([Advanced](advanced.md#check-and-repair-the-doctor)).

Rebuild your media once. The pictures made from phone photos had the
wrong sizes and still said where the photo was taken; this makes them again
from the originals, and removes the GPS position from the records. Animated
images are served animated again:

```bash
mix phx_media_library.doctor --rebuild --dry-run    # shows the plan
mix phx_media_library.doctor --rebuild
```

It makes every WebP, AVIF, conversion, variant and placeholder again, so on a
large library run it per collection with `--collection`, at a quiet time.
URLs stay the same except for widths that change, so files cached by browsers
or a CDN stay until they expire or you clear them. Copies a media item
has are made again also when its collection no longer asks for them, as they
are still served.

Two kinds of media keep the old files, position included: conversions your
model no longer declares, and media in the trash, whose records keep it too.
After restoring an item, rebuild it with `--id`, and clean its original as
below.

If you store phone videos, correct their recorded sizes too. It also makes
their posters again. This needs
FFmpeg, and on S3 it downloads each video whole into memory, so choose the
machine for it:

```bash
mix phx_media_library.doctor --rebuild --only videos
```

A WebP whose original is gone (`keep_original: false`) can't be made again,
so the rebuild reports it as failed. The next command cleans it.

Images uploaded before 0.11 still have their metadata, GPS position included.
To remove it, take a backup if you may want it later, then run this last:

```bash
mix phx_media_library.doctor --rebuild --only originals --dry-run
mix phx_media_library.doctor --rebuild --only originals
```

It replaces each stored original with its clean copy, or the WebP where the
original is gone, and updates its size and checksum. It follows
`strip_metadata:`, and can't be undone. An original whose checksum doesn't
match its record is reported and left alone. The URLs stay the same, so purge
your CDN afterwards, and delete old versions if your bucket keeps them.

One more repair is worth a look:

```bash
# Makes the WebP, AVIF, variants and placeholders that direct uploads and
# imports missed in collections without conversions.
mix phx_media_library.doctor --regenerate --dry-run
```

If your app calls `clear_collection/2` or `clear_media/1` on records with
media preloaded, 0.10 may have left files in storage. On a local disk,
`mix phx_media_library.clean` lists them
([Advanced](advanced.md#clean-orphaned-files)).

## Changes you may notice

### Uploads

- **Direct uploads** of images are checked against the collection's
  `max_pixels` and dimension limits, so `complete_external_upload/4` can
  return those errors. They also get their metadata, WebP, AVIF, variants
  and placeholder.
- **Custom properties** can't set `avif`, `webp`, `webp_width`,
  `webp_height`, `conversions_disk` or `cropped_at`, which the library keeps
  about its own files. You get
  `{:error, {:reserved_properties, keys}}`. `update_custom_properties/2` also
  refuses `focal_point`. If your app keeps a value of its own there, move it to
  another name: one like `%{"x" => 0.3, "y" => 0.2}` now changes how
  conversions are cropped when they are made again.
- **Uploads inside your own transaction** get their conversions with the
  default `Task` processor. The task waits up to a minute for the commit.
- PNG files with EXIF data have it in `metadata["exif"]`.
- Cropped conversions no longer carry the photo's EXIF thumbnail, which
  still showed what was cropped away.

### Photos and videos from phones

- The `width` and `height` of a portrait phone photo or video are those
  shown. They were swapped. If your code swaps them back by looking at
  `metadata["exif"]["orientation"]`, remove that.
- Files made from a photo carry no EXIF, XMP or IPTC, so no GPS position,
  camera or copyright note either. The uploaded image is stored without them
  too, and without the video of a motion photo. It keeps its HDR.
- `media.size` and `media.checksum` are those of the stored file, so they can
  differ from the file the user has. A `:checksum` you pass to
  `complete_external_upload/4` is replaced when the file changed.
- `metadata["exif"]` has no `"gps"`.
- `min_width`, `max_height` and the other dimension limits compare the size
  as shown too.
- A custom image processor should turn the image upright in `open/1`, as the
  recorded sizes are those of the upright image.

### Animated images

An animated GIF or WebP is served as uploaded. It no longer gets a WebP, AVIF
or responsive variants, which were still pictures, and `keep_original: false`
keeps it. Large GIFs are therefore served in full; limit them with `max_size`.
Conversions show the first frame, as before. An animation whose original
`keep_original: false` already deleted is lost; upload it again.

### Deleting and reordering

- On S3, deleting media with two files or more takes one request. **Storage
  telemetry** reports it as one `:delete_many` event with all the `paths`,
  instead of a `:delete` for each file. Change handlers that count deletes
  ([Telemetry](telemetry.md#storage-operations)).
- Files that can't be deleted from storage are logged as a warning.
- `reorder/3` with only some of a collection's IDs puts the other items
  after them. An invalid ID is ignored instead of raising.

### Files on S3

Files are stored with their content type, which only direct uploads had.
Opened by their URL, images, videos, audio and PDFs show in the browser, where
they may have been downloaded before. Everything else, SVG and HTML included,
is still downloaded, and an SVG now shows in an `<img>`
([Storage](storage.md#content-types-on-s3)).

Files already stored keep the type they have until they are stored again.
Browsers show JPEG, PNG, WebP and AVIF without it, so most apps have nothing
to do. To give them one, copy the objects onto themselves with their
new headers, one extension at a time, for example with the AWS CLI. The copy
loses what you don't repeat, so add `--cache-control` and `--acl` if your disk
sets `cache_control:` or `acl:`; without its ACL, a public file becomes
private. Other providers need `--endpoint-url`:

```bash
aws s3 cp s3://my-bucket/ s3://my-bucket/ --recursive \
  --exclude "*" --include "*.svg" --metadata-directive REPLACE \
  --content-type image/svg+xml --content-disposition attachment
```

### Video posters

`media.responsive_images["poster"]` no longer has a `"url"` for new videos.
If your code reads it, call `PhxMediaLibrary.poster_url/2`, which also works
for videos already stored.

### Video thumbnails

If your server has FFmpeg, videos now get the conversions their collection
declares, made from the poster. That is more files and background work per
video. To keep a conversion from them, put videos in their own collection and
name the others in the conversion's `collections:`; `placeholder: false` on the
videos' collection leaves out the placeholder. Videos already stored get theirs
from `doctor --regenerate`.

### Custom storage adapters

- `put/3` gets the original's `:content_type` in its options. Files made from
  it come without one; take it from the path with `MIME.from_path/1` if your
  storage needs a type.
- The optional `delete_many/2` deletes several files at once
  ([Storage](storage.md#behaviour-callbacks)).

### Temporary files

Temporary files can be read only by the user your app runs as, and have
random names. This matters to you only if a custom image processor or
document renderer runs as another user.

## New in 0.11

| Feature | Where |
|---|---|
| Focal points: `set_focal_point/2`, and `crop:` on conversions | [Focal points](collections-and-conversions.md#focal-points) |
| Video thumbnails: conversions made from a video's poster | [Video thumbnails](collections-and-conversions.md#video-thumbnails) |
| Conversions on another disk: `conversions_disk:` | [Storage](storage.md#conversions-on-another-disk) |
| Signed responsive images and posters: `srcset/4`, `poster_url/2`, `url_opts` on the components | [Private images](storage.md#private-images) |
| `strip_metadata:`, what uploaded images keep | [Phone photos](collections-and-conversions.md#phone-photos-and-their-metadata) |
| `doctor --rebuild --only metadata`, `originals` or `videos` | [Advanced](advanced.md#check-and-repair-the-doctor) |
| Compile warnings for undeclared collections | [Collections & conversions](collections-and-conversions.md#collections) |
| `delete_many/2`, an optional callback for storage adapters | [Storage](storage.md#behaviour-callbacks) |
| `metadata["animated"]` and `Pipeline.animated?/1`, for GIF and WebP | [Animated images](#animated-images) |
