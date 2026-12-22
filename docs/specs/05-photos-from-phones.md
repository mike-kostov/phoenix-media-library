# Spec 05: Photos and videos from phones

Status: in progress, asked for by Mike on 2026-12-22 after a comparison with
other media libraries.

A phone stores a portrait photo or video lying on its side, with a note that
says how to turn it, and adds the place it was taken. The library measured
the file as it lies, and copied everything else in it into each file it made.

Acceptance criteria:

1. The recorded width and height, the variants' widths and the pixels of the
   files the library makes are those of the photo as shown, for all eight
   EXIF orientations. Limits compare the same size.
2. A video's recorded width and height are those of the video as shown.
3. No file the library makes carries EXIF, XMP, IPTC or a GPS position, and
   the record holds no GPS position. A color profile the photo needs stays.
4. An animated image is served animated: no still copy takes its place, and
   `keep_original: false` keeps it.
5. `doctor --rebuild` brings stored media up to date and leaves none of the
   replaced files behind.

Out of scope: animated PNG, which libvips reads as a still image; animated
conversions; and the uploaded file itself. That one is stored as it came,
with everything in it, and is served where there is no WebP. Whether the
library should clean it is Mike's decision.
