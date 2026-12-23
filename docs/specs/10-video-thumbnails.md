# Spec 10: Conversions for videos

Status: done for 0.11.0, asked for by Mike on 2026-12-23.

A video gets one picture, a poster frame in full size, when FFmpeg is
installed. The conversions its collection declares are skipped, so a list of
videos has no thumbnails, or loads a full frame for each.

The conversions of a video are now made from its poster, as those of a PDF are
from its first page:

```elixir
collection :clips, accepts: ~w(video/mp4) do
  convert :thumb, width: 300, height: 170, fit: :cover
end
```

```heex
<.media_img media={@clip} conversion={:thumb} />
```

Acceptance criteria:

1. A video with a poster gets its collection's conversions, their responsive
   sizes and a placeholder, in the background, in the formats images get.
   `format: :original` is the poster's, JPEG. The video stays the original:
   it is what `url/1` gives.
2. Without FFmpeg, or when no frame can be read, the upload succeeds without
   them, as before, and is done at once.
3. It holds for uploads, remote URLs, copies and moves, and for imports, which
   made no poster.
4. The doctor reports what a video with a poster is missing, a lost poster
   file included, and makes it.
   `--rebuild` includes videos. `--rebuild --only videos` makes the posters
   too, for videos stored without.
5. The gallery and `MediaLive` show the thumbnail. A focal point and
   `conversions_disk:` work as for images.

Not included: videos sent straight to S3. They aren't downloaded, so they have
no poster until `doctor --rebuild --only videos` makes one, which downloads
them.
