# 0079 — Drive the service through the tx client with a per-run configuration

- **Status:** Proposed
- **Date:** 2026-11-26
- **Deciders:** Roman Chornyi (owner), recorded with Claude during `design`

## Context

The routine has to upload English source files and download every locale's translations and the service's copy of the English source. The Transifex client `tx` 1.6.17 is installed and already serves the Watch and App Store resources through the repository's `.tx/config`; the Developer's credentials live in `~/.transifexrc`. During the Translation sync pause the app's resources were removed from `.tx/config` so that a bare `tx push` / `tx pull` could not touch them. The pull must tell a real translation from the English stand-in the service fills in for an untranslated text (AC-03).

## Decision drivers

- AC-07: the push refuses to send anything other than English source texts.
- AC-03: a stand-in for a missing translation counts as no translation; a translation saved word-for-word as the English source is a Service translation.
- The routine uses the Developer's existing access; no new credentials, none stored in the repository.
- Source push + translation pull + summary in ≤ 5 min.

## Considered options

1. **The `tx` client with a configuration the routine writes per run** — a `.tx/config` in a throwaway folder whose file filters point into that folder; pulls `Localizable.strings` in `--mode onlytranslated` and `Localizable.stringsdict` in `--mode translator`.
2. **The service's REST API, called from Python** — asynchronous download jobs, paging and per-string data (translation state, review state, dates), with the token read from `~/.transifexrc`.

## Decision outcome

**Chosen:** option 1 — the routine runs `tx` against a configuration it writes into a fresh throwaway folder for each run, and never adds the app's resources to the repository's `.tx/config`. It reuses the client and credentials the Developer already has, keeps a bare `tx` command in the repository away from the app's texts, and costs a fraction of the code an API client would.

The rules:
- Push: the throwaway folder holds only `en.lproj/Localizable.strings` and `en.lproj/Localizable.stringsdict`; the routine runs `tx push --source` for the two resources and never passes `--translation`. Before calling `tx` it checks that the upload set holds English files only and stops with exit 2 otherwise (AC-07). After the upload it runs `tx pull --source` again and compares the service's keys with the upload set, naming any key that differs (source coverage).
- The per-run configuration uses the host of the repository's `.tx/config`, by whose exact name `tx` finds the Developer's token, and sets `keep_translations = true` for both resources: without it `tx` asks the service to discard the translations of a key whose English changes (tx 1.6.17). `tx` reads that key, and knows the `--keep-translations` flag the push also passes on every upload, only from 1.6.8; an older `tx` ignores the key, so the push checks `tx --version` and stops before the first upload on an older or unreadable one. What the service does is confirmed after the first such push; a kept translation is held back by the pull until it is re-translated, where the pull has the record of the pull before that push (AC-15).
- Pull: `tx pull --all --mode onlytranslated` for the `.strings` resource, `tx pull --all --mode translator` for the `.stringsdict` resource, plus `tx pull --source`, all into the throwaway folder; the Catalog is touched only after every download finished.
- Every `tx pull` and `tx push` gets `--silent`: `tx` 1.6.17 writing to a pipe cuts each line about a resource to 78 characters, so the line `Resource <project>.<resource> does not exist`, which a pull prints with exit 0, would not reach the routine whole; with `--silent` it does, and only the progress lines are left out. The routine runs the `tx` found on `PATH` by its absolute path, since each call runs in the throwaway folder.
- The routine never prints or stores credentials; a refusal by the service is reported as «the service refused access» (AC-06).

## Consequences

**Positive**
- No new integration, credential path or dependency; the same client as the Watch and App Store routine.
- Defence in depth for AC-07: even a wrong flag has no translated file to send.

**Negative**
- The service's documentation names what each mode returns for an untranslated text: `onlytranslated` leaves it empty in a `.strings` export and brings the English in a `.stringsdict` export; `translator` leaves it empty in a `.stringsdict` export. A read-only pull of the real project into a throwaway folder confirms it before the first real pull. What the service does with a translation when a key's English changes is not documented; only a read-only pull after the first push that changes the English of an existing key shows it.
- `tx` 1.6.17 may send an empty file when it retries an upload after a busy or failing service answer ([transifex/cli#266](https://github.com/transifex/cli/issues/266), open, no release fixes it), and the service then drops that resource's translations. The read-back after the upload finds a resource left with fewer than half of the upload set's keys and names the backup taken just before the push; every other stop once an upload may have reached the service names it too, and a later push whose service source holds fewer than half of the upload set's keys in a resource, while a pull record is at `HEAD` or the service holds a key in either, stops before it sends anything; a service without a key and without a record was never pushed to. The same stop meets a source that grew to more than twice the service's keys; it has no bypass, and its message names both causes. Restoring translations from the backup is a step in the service, not a command of the routine. A failure `tx` reports without a refusal may come after the service took the file, so the push reports that resource as one that may or may not have reached the service.
- The routine sees no per-string review state; AC-02 takes a translation whatever its review state, so nothing depends on it.

**Neutral**
- Swapping the transport for the REST API later touches only the service adapter; the converter and the merge stay.

## Links

- Related ADR: [0076](0076-feed-the-existing-strings-and-stringsdict-resources-from-the-catalog.md) (the files it moves)
- Feature summary: [docs/features/translation-sync/README.md](../features/translation-sync/README.md)
