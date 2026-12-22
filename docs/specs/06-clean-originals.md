# Spec 06: Uploaded images without their metadata

Status: in progress, asked for by Mike on 2026-12-22, after spec 05 left the
uploaded file as it came.

A phone writes into a photo where and when it was taken, and an editor such
as Photoshop writes who edited it and how. The files the library makes carry
none of that since spec 05, but the uploaded file did, and it can be
downloaded.

`config :phx_media_library, strip_metadata:` sets what is removed from it,
and `strip_metadata:` on a collection overrides that:

| Value | Removed |
|---|---|
| `true` (default), `:all` | All EXIF, and all of `:metadata` |
| `:metadata` | What editors leave: XMP, IPTC, Photoshop blocks, comments, content credentials, data appended to the picture |
| `:gps` | The GPS position, in EXIF and XMP, and the video of a motion photo, which has one too |
| A list, `[:gps, :metadata]` | Each of these; the camera and the date stay |
| `false` | Nothing |

Acceptance criteria:

1. A JPEG, PNG, WebP, AVIF or HEIC is stored without what the setting
   removes, however it arrives: upload, URL, import, copy, move or direct
   upload to storage.
2. Its pixels are the same, bit for bit. The color profile stays, and so does
   the orientation of a photo that is stored turned.
3. The record's size and checksum are those of the stored file. It keeps the
   EXIF it had, without the GPS position.
4. The file the caller passed isn't changed.
5. A file that is damaged, or built to be slow, neither fails the upload nor
   blocks it for long.
6. A value that isn't valid raises, for a collection when it is declared.
7. Works without `:image`.
8. `doctor --rebuild --only originals` does the same for media already
   stored, and only when asked by name.

Out of scope: GIF, TIFF, SVG and other image types, PDFs, and videos. They
are stored as they came. A video can hold a GPS position too.
