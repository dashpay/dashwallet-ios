# 0078 — Push additively until the first translation pull is recorded

- **Status:** Proposed
- **Date:** 2026-11-26
- **Deciders:** Roman Chornyi (owner), recorded with Claude during `design`

## Context

A source push replaces a resource's source on the service: a key missing from the uploaded file disappears from the resource with its translations. The service still holds the Service translations of the 68 Moved keys under their old keys, and the translation pull takes them into the Catalog under the current keys through the key map (AC-09). A push that ran before that pull and sent only the Catalog's keys would delete them first. The same holds for keys that the Catalog no longer has but whose translations the first pull should still compare. The loss would be irreversible on the service (at best they survive as translation-memory suggestions).

## Decision drivers

- AC-01: before the first pull has completed, a push removes no text from the service; every push after it from a branch whose newest pull is merged leaves only the Catalog's texts other than its Unused entries.
- AC-09: a push run before the first pull has not removed the Service translations stored under old keys.
- AC-17: Unused entries are never sent.

## Considered options

1. **Additive until the pull record is merged** — before the push, read the service's current English source; while the commit of `scripts/localization/LAST_TRANSLATION_PULL.md` is not in `origin/develop`, upload the Catalog's texts plus every service key the upload set lacks, with the service's own English; once it is, upload exactly the Catalog's texts other than Unused entries.
2. **Never remove without an explicit flag** — every push is additive; removal happens only with a `--remove-old` flag, refused while no pull record exists.

## Decision outcome

**Chosen:** option 1 — the push decides from the pull record's commit at `HEAD`, and whether `origin/develop` has it, whether it may remove texts, so AC-01 and AC-09 hold also when a Developer pushes out of order, and the steady state after the first pull needs no flag to remember. The routine itself pushes only from an up-to-date `develop` after the pull is merged and another pull changed nothing (TRANSLATION_SYNC.md §2), and the push itself fetches `develop` and sends exactly only the Catalog of its tip.

The rules:
- The push first downloads the service's English source of both resources into the run's throwaway folder (read-only on the service).
- «Recorded» means merged: the newest commit at `HEAD` that changed `scripts/localization/LAST_TRANSLATION_PULL.md` is in `origin/develop` as the push fetches it just before (`git fetch origin +refs/heads/develop:refs/remotes/origin/develop`, then `git merge-base --is-ancestor`); a push whose `HEAD` holds a record stops before any download, sending nothing, when that fetch fails. A record that is only written, with the Catalog as at `HEAD`, does not count: the push reads `HEAD` alone. One committed on a pull's branch does not count either, so a push run from there stays additive (after the squash merge too: the branch's own commit is not in `origin/develop`). A push needs no flag, and a pull branch that is abandoned has removed nothing. A push without a record at `HEAD` does not fetch.
- An exact push sends only the Catalog of the current `develop`: once the record is merged, the push stops before any download, sending nothing, unless the Catalog it uploads is byte for byte the one at the fetched `origin/develop`'s tip. A branch cut after a merged pull whose Catalog is still `develop`'s pushes exactly; one behind `develop`, a hotfix branch or one with Catalog changes of its own stops, so it cannot remove keys a newer `develop` added, with the translations made for them since. A push, in either mode, also stops when the Catalog on disk is not the one at `HEAD`.
- Not recorded: the upload set is the Catalog's texts other than Unused entries, plus every service key that set lacks — a key only the service has, or an Unused entry the service holds — carrying the service's English unchanged. Nothing is removed and no Catalog text of an Unused entry is sent (AC-17); a key the Catalog sends keeps the Catalog's English.
- Recorded: the upload set is exactly the Catalog's texts other than Unused entries; old keys, Moved keys' old copies, Unused texts and plain copies of counted phrases leave the service.
- The push reports how many keys it added, updated, kept (additive) and removed, per resource.

## Consequences

**Positive**
- A push before the first pull is merged removes no Moved key's Service translation.
- The record that moves the wording checks' reference (ADR-0077) also switches the push to its steady state — one fact, one read.

**Negative**
- After a push from a branch whose pull is not merged, Translators also see obsolete texts that the Catalog no longer uses.
- A push before the first pull is merged still updates the English, and the pull record that would refuse a translation of the old English (AC-15) is then only on the unmerged branch: the routine forbids it, the code does not.
- A translation a Translator saves for the old English after the last pull and before the push is taken by the next pull; the pull directly before every push keeps that time short (TRANSLATION_SYNC.md §2).
- The first exact push removes the old keys, the Unused texts, and the copy of a key in the resource its shape no longer belongs to (a counted phrase's plain copy, as of `%d used`), with every translation the pull refused under them; only the backup taken before it keeps those, so they are fixed on the service before it (TRANSLATION_SYNC.md §2).
- The push needs a read of the service's source before every upload, which adds time to the routine (within the routine's 5-minute budget).

**Neutral**
- A push from a branch without a merged record (for example `develop` before the first pull's pull request merges) is additive: it removes nothing.

## Links

- Related ADR: [0077](0077-take-the-wording-checks-reference-from-the-catalog-of-the-last-translation-pull.md) (writes the record)
- Feature summary: [docs/features/translation-sync/README.md](../features/translation-sync/README.md)
