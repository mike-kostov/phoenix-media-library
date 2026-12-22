# Spec 04: Reuse local files while processing

Status: in progress, asked for by Mike on 2026-12-22.

On remote storage, uploads and jobs download files they have just made or
already hold: an upload its original, a job the original twice and every
conversion twice (once for its variants, once for its placeholder).

Acceptance criteria:

1. An upload to S3 downloads nothing, except with `keep_original: false`,
   where the job runs during the upload (see 2).
2. A job on S3 downloads the original once, and nothing else.
3. The stored files and the record are the same as before, on every disk,
   for images and PDFs.
4. A job that ends, failed or not, leaves none of the files it keeps, and
   nodes that share a temporary folder don't mix them up. The library's other
   temporary files are as before (`docs/backlog.md`).
