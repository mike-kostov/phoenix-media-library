# ADR-028: Files go only to declared collections

## Status
Accepted (Mike, 2026-12-22)

## Date
2026-12-22

## Context
`to_collection(:imags)` was accepted for a model that declares `:images`.
The file was stored without the accepted types, size and other limits of the
collection it was meant for, and nothing said so. The same held for a model
that declares no collections: any file of any size was accepted.

## Decision
- Adding a file to a collection the model doesn't declare raises
  `ArgumentError`, also in a model that declares none. This covers uploads,
  copies and moves, and both steps of a direct upload. An import reports the
  entry as failed and goes on, as for any other exception.
- `allow_media_upload/3` and `MediaLive` raise when the upload form opens.
- Compiling a model warns when it declares no collections, or when
  `has_media/1` or a conversion's `collections:` names one it doesn't
  declare.
- Media already stored under such a name can still be read, moved and
  deleted. `MediaLive` doesn't show it, as it also uploads;
  `<.media_gallery>` does.

## Alternatives Considered

### Log a warning and accept the file
- Pros: breaks no app.
- Rejected: the file is stored unchecked, and a log line is easy to miss.

### Return `{:error, reason}`
- Pros: failures of an upload are returned elsewhere.
- Rejected: a wrong name is a mistake in the code, not something that goes
  wrong at runtime. Apps show a general "upload failed" for an error, or
  ignore it, and the typo stays hidden.

### Allow it in models that declare no collections
- Rejected: declaring the first collection would turn every other name into
  an error, and these models have the least protection.

### Check the name in `to_collection/3` at compile time
- Not possible: it is a function, and the compiler doesn't know which model
  it is called with.

### A compile error instead of a warning
- Rejected: a model that never receives files would stop its app from
  compiling. `mix compile --warnings-as-errors` gives those who want it an
  error.

## Consequences
- A breaking change, without a deprecation (ADR-027).
- Every model needs a `collection` line for each name it uses. A collection
  without options has no limits, as before.
- A schema that doesn't `use PhxMediaLibrary.HasMedia` can't receive files.
