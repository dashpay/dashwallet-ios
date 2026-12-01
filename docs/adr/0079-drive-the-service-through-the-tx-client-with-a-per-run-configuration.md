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

1. **The `tx` client with a configuration the routine writes per run** — a `.tx/config` in a throwaway folder whose file filters point into that folder; pulls in `--mode onlytranslated`.
2. **The service's REST API, called from Python** — asynchronous download jobs, paging and per-string data (translation state, review state, dates), with the token read from `~/.transifexrc`.

## Decision outcome

**Chosen:** option 1 — the routine runs `tx` against a configuration it writes into a fresh throwaway folder for each run, and never adds the app's resources to the repository's `.tx/config`. It reuses the client and credentials the Developer already has, keeps a bare `tx` command in the repository away from the app's texts, and costs a fraction of the code an API client would.

The rules:
- Push: the throwaway folder holds only `en.lproj/Localizable.strings` and `en.lproj/Localizable.stringsdict`; the routine runs `tx push --source` for the two resources and never passes `--translation`. Before calling `tx` it checks that the upload set holds English files only and stops with exit 2 otherwise (AC-07). After the upload it runs `tx pull --source` again and compares the service's keys with the upload set, naming any key that differs (source coverage).
- The per-run configuration uses the host of the repository's `.tx/config`, by whose exact name `tx` finds the Developer's token, and sets `keep_translations = true` for both resources: without it `tx` asks the service to discard the translations of a key whose English changes (tx 1.6.17). What the service does is confirmed after the first such push; a kept translation is held back by the pull until it is re-translated, where the pull has the record of the pull before that push (AC-15).
- Pull: `tx pull --all --mode onlytranslated` for both resources plus `tx pull --source`, all into the throwaway folder; the Catalog is touched only after every download finished.
- The routine never prints or stores credentials; a refusal by the service is reported as «the service refused access» (AC-06).

## Consequences

**Positive**
- No new integration, credential path or dependency; the same client as the Watch and App Store routine.
- Defence in depth for AC-07: even a wrong flag has no translated file to send.

**Negative**
- What `--mode onlytranslated` returns for an untranslated text, and what the service does with a translation when a key's English changes, are not documented for these formats. The first is confirmed with a read-only pull of the real project into a throwaway folder before the first real pull, the second only with one after the first push that changes the English of an existing key.
- The routine sees no per-string review state; AC-02 takes a translation whatever its review state, so nothing depends on it.

**Neutral**
- Swapping the transport for the REST API later touches only the service adapter; the converter and the merge stay.

## Links

- Related ADR: [0076](0076-feed-the-existing-strings-and-stringsdict-resources-from-the-catalog.md) (the files it moves)
- Feature summary: [docs/features/translation-sync/README.md](../features/translation-sync/README.md)
