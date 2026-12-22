# Spec 06: Uploaded images without their metadata

Status: done for 0.11.0, asked for by Mike on 2026-12-22, after spec 05 left the
uploaded file as it came.

A phone writes into a photo where and when it was taken, and an editor such
as Photoshop writes who edited it and how. The files the library makes carry
none of that since spec 05, but the uploaded file did, and it can be
downloaded.

`config :phx_media_library, strip_metadata:` sets what is removed from it,
and `strip_metadata:` on a collection overrides that. The default is a list
that says what goes, `[:gps, :exif, :editor_meta]`:

| Value | Removed |
|---|---|
| `:gps` | The GPS position, in EXIF and XMP |
| `:exif` | All EXIF: the camera, the dates, and the position in it |
| `:editor_meta` | What editors leave: XMP, IPTC, Photoshop blocks, comments, content credentials, previews appended to the picture. EXIF stays |
| A list of these | Each of them |
| `:all` | All of them, like the default |
| `false` | Nothing |

What the photo needs to look right stays with every value: how it is turned,
its color profile, and its HDR gain map with the numbers it is used with. The
video of a motion photo goes with every value but `false`, as it has a
position of its own.

Acceptance criteria:

1. A JPEG, PNG, WebP, AVIF or HEIC is stored without what the setting
   removes, however it arrives: upload, URL, import, copy, move or direct
   upload to storage.
2. Its pixels are the same, bit for bit. The color profile stays, and so does
   the orientation of a photo that is stored turned. An HDR photo is still
   one, just as bright, for Apple's and Google's readers.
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
