# ADR-030: The conversions disk is kept on the record, and full-size files stay with the original

## Status

Accepted, 2026-12-23 (spec 09).

## Context

`conversions_disk:` puts conversions on another disk than the original. Two
things had to be decided: how a media item knows where its conversions are, and
which of the files made from an original count as conversions.

## Decision

**The disk is recorded on each media item**, in
`custom_properties["conversions_disk"]`, when it differs from `disk`. The
setting is read only when media is added, as for `disk`.

- Read from the model each time, a changed setting would point every stored
  item at files that aren't there.
- A column, as Spatie's library has, needs a migration in every app for a value
  most rows won't have. The property sits with `webp` and `avif`, which name
  the library's files too, and is protected like them.

**Only conversions and their responsive sizes go there.** The WebP, AVIF and
responsive sizes of the original stay on its disk, and so does a video's
poster. They show the whole picture, up to full size, so a private original
would become public with them. An app that wants a large public version declares
a conversion for it, and so decides its size.

## Consequences

- An app that only wants cheap storage for originals shows a conversion in its
  pages, not the original.
- A conversion with the original's shape no longer shares its responsive sizes
  when the disks differ (ADR-024), so it stores its own.
- Queries by conversions disk have to look into JSON. `clean` reads all media
  instead.
