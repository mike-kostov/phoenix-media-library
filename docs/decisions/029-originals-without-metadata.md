# ADR-029: Uploaded images are stored without their metadata

## Status
Accepted (Mike, 2026-12-22)

## Date
2026-12-22

## Context
A phone photo says where it was taken. The library stored the uploaded file
as it came, so anyone who could download it could read the position. Users
rarely know that it is there, and an app's developer has no reason to look.

## Decision
- `strip_metadata:` says what is removed from an uploaded image before it is
  stored. It resolves like the other settings (ADR-004), and is on by
  default, for everything: `[:gps, :exif, :editor_meta]`. A shorter list or one
  of these removes less, `false` nothing, and `:all` is short for the list.
- The default is the list and not `true` or `:all`, so that whoever reads the
  setting sees what it does. There is no `true`: it would be a second name
  for the same.
- What the photo needs to look right always stays, whatever the value: how it
  is turned, its color profile, and its HDR gain map. Of the metadata the gain
  map's numbers are in, only the numbers stay.
- The library edits the file itself: it copies the picture's own bytes and
  leaves out the metadata. That is done for JPEG, PNG, WebP, AVIF and HEIC.
- The record is made from the file as it came, so `metadata["exif"]` still
  has the camera and the date, without the position.
- An image whose structure can't be followed is stored as it came, with a
  warning in the log.
- Stored media changes only with `doctor --rebuild --only originals`. A plain
  `--rebuild` leaves originals alone.

## Alternatives Considered

### Off by default
- Pros: no app's files change without its developer knowing.
- Rejected: the apps that need it most are those that don't know about it.
  Before 1.0 a default can change (ADR-027), and `false` brings the old
  behaviour back.

### Save the image again with libvips
- Pros: little code, and every format libvips writes.
- Rejected: JPEG, WebP, AVIF and HEIC lose quality each time they are saved,
  encoding a large photo takes far longer than copying it, and `:image` is
  optional.

### A tool such as ExifTool
- Rejected: one more program on every server, for five formats.

### Refuse an image that can't be cleaned
- Rejected: a photo that opens everywhere would fail to upload because of a
  stray byte. The log says which collection it went to.

## Consequences
- A breaking change: an app that needs the uploaded file unchanged, such as a
  photographer's archive, has to set `strip_metadata: false`.
- The video of a motion photo goes with every value, as it has a position of
  its own. A preview appended to a JPEG goes with `:editor_meta`, as it can show
  what an editor cut off. In a HEIC, further images are parts of the file like
  the picture, and stay.
- What the library must keep for HDR follows ISO 21496-1, Adobe's gain map
  XMP and Apple's own way. A new way needs a change here, or its photos are
  shown without HDR.
- An image is read whole into memory once while it is stored. Before, it was
  only copied in chunks.
- The library has its own reader of five file formats, which gets files from
  strangers. It checks every length it reads, limits how much work a file can
  cause, and is tested with damaged files.
- A direct upload and `doctor --only originals` replace the file inside the
  transaction that saves the record, so a failure changes neither. Only a
  storage that stores the file, reports an error and then can't be read
  leaves them apart, which is logged. On SQLite other writes wait for that
  upload.
