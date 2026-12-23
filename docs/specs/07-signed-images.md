# Spec 07: Signed URLs for responsive images and posters

Status: done for 0.11.0, asked for by Mike on 2026-12-23.

`signed_url/3` signs one file. `srcset/3`, the image components and the video
player can't, so a private image is shown in one size only, and a private
video without its poster.

`srcset/4` takes the options of `url/3`, and the components take them as
`url_opts`:

```elixir
PhxMediaLibrary.srcset(media, :preview, nil, signed: true, expires_in: 300)
```

```heex
<.responsive_img media={@photo} url_opts={[signed: true, expires_in: 300]} />
```

Acceptance criteria:

1. Every URL a component renders for a file of the media carries the options:
   `src`, each `srcset`, each `<source>`, the poster and the download link.
2. Without options, the markup and the URLs are what they were.
3. On local disks a signed `srcset` works through `Plug.MediaDownload`, also
   with `require_signed: true`.
4. A poster's URL is made when it is shown, by the new `poster_url/2`. It was
   made at upload and stored, so it was never signed, kept an old `base_url`,
   and the upload of a video to a private R2 disk raised.
5. `cache_bust: true` works in a `srcset` too. It adds nothing to a presigned
   S3 URL, which it broke.
