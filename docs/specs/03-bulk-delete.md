# Spec 03: Bulk delete

Status: done for 0.11.0, asked for by Mike on 2026-12-22.

Deleting one media item sends a request per file: 25 for a photo with
three conversions and responsive variants. S3 deletes up to 1,000 keys in
one request (DeleteObjects).

Acceptance criteria:

1. Deleting a media item on S3 sends one request for all its files.
   Clearing a collection, or purging a record's trash, sends one per 1,000
   files, not one per item. The doctor's purge still goes item by item, as it
   reports on each.
2. When the bulk request fails, or reports a key as failed, all its files
   get the single deletes they got before. A refusal costs little time, and
   what still can't be deleted is logged by path.
3. `delete_many/2` is an optional storage callback. Adapters without it,
   such as local disks and custom ones, behave as before.
4. Every storage telemetry event still has a `path`.
5. A path deletes the file `put/3` stored under it, slashes included.
