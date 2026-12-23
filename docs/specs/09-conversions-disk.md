# Spec 09: A disk of their own for conversions

Status: done for 0.11.0, asked for by Mike on 2026-12-23.

All files of a media item are on one disk. An app that sells photos, or keeps
them on cheap storage, wants the originals in a private bucket and the
thumbnails in a public one behind a CDN.

```elixir
collection :photos, disk: :private, conversions_disk: :public
```

It can also be set for the app (`config :phx_media_library, conversions_disk:`)
and for one upload (`to_collection(:photos, conversions_disk: :public)`). The
upload's wins, then the collection's, then the config's; without any, the
conversions are on the media's own disk, as before.

| On the conversions disk | On the media's disk |
|---|---|
| Conversions, and their responsive sizes | The original |
| | Its WebP and AVIF, and its responsive sizes |
| | A video's poster |

What is made of the whole picture stays with it, so nothing in full size
becomes public unless the model declares a conversion for it (ADR-030).

Acceptance criteria:

1. Files, URLs, `srcset`s and local paths follow the table, in every way media
   is added: upload, URL, import, direct upload, copy and move.
2. A disk that isn't configured fails the upload before anything is stored.
3. Deleting, renaming, moving and a failed upload clean up on both disks. The
   doctor finds files missing on either. `phx_media_library.clean` doesn't
   take conversions for orphaned files.
4. A conversion with the original's shape gets responsive sizes of its own
   when the disks differ: it can't share the original's (ADR-024).
5. Media keeps the disk it was stored with when the setting changes.
   `doctor --rebuild --only conversions_disk` moves the conversions of stored
   media to the disk now set, without making them again. A small file
   written first shows whether the two are names for one bucket or directory;
   then nothing is copied or deleted. The old files are deleted only once the
   record names the new disk, and it does so only if nothing has changed since
   they were copied; else the move starts again. After an error the record and
   the old files are as they were.
6. No migration.
