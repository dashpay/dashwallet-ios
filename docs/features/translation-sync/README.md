# Translation sync of the String Catalog

**Owner:** romchornyi

## Why

After the main app's texts moved to one String Catalog, they were neither sent to nor taken from the
translation service (the translation sync pause). Translators could not see new English texts, and
about 3,000 translations made on the service never reached the app.

## What changed

- **A routine sends the English and takes the translations back.**
  `python3 scripts/localization/translation_sync.py pull`, then, once that pull is merged, `push` (with a second pull directly before it), run by hand before a release. How
  to run it: [`scripts/localization/TRANSLATION_SYNC.md`](../../../scripts/localization/TRANSLATION_SYNC.md).
- **The service keeps its two resources**; the routine converts the Catalog to and from the Apple list
  formats. [ADR-0076](../../adr/0076-feed-the-existing-strings-and-stringsdict-resources-from-the-catalog.md).
- **The wording checks follow the last pull.** The zero-loss check's release mode and the plural-form
  fixture take the Catalog at the commit of `scripts/localization/LAST_TRANSLATION_PULL.md` as their
  reference. [ADR-0077](../../adr/0077-take-the-wording-checks-reference-from-the-catalog-of-the-last-translation-pull.md).
- **The push never removes a key**; it lists the keys the Catalog lacks, and a person removes the obsolete ones in the service's editor.
  [ADR-0078](../../adr/0078-never-remove-a-key-in-a-source-push.md).
- **The routine downloads with `tx` from a throwaway folder and uploads the English source through the REST
  API**, the whole file on every attempt; the repository's `.tx/config` keeps only the Watch and App Store resources. [ADR-0090](../../adr/0090-download-through-the-tx-client-and-upload-through-the-rest-api-with-the-credentials-read-once-per-run.md).

## Design

The four records above; the commands, messages and file formats: [`TRANSLATION_SYNC.md`](../../../scripts/localization/TRANSLATION_SYNC.md).
