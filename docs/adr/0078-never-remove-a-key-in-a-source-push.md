# 0078 — Never remove a key in a source push

- **Status:** Proposed
- **Date:** 2026-11-26, revised 2026-12-03 (twice)
- **Deciders:** Roman Chornyi (owner), recorded with Claude during `design`; revised by the owner in the review of PR #1559

## Context

A source push replaces a resource's source on the service: a key missing from the uploaded file disappears from the resource with its translations. The service still holds the Service translations of the 68 Moved keys under their old keys, and the translation pull takes them into the Catalog under the current keys through the key map (AC-09). A push that sent only the Catalog's keys would delete them, and the loss would be irreversible on the service (at best they survive as translation-memory suggestions).

The first draft of this decision removed keys once the pull record was merged into `develop` ("exact" mode), guarded by fetching `develop` and comparing its Catalog with the one pushed. Review of PR #1559 showed that guard cannot close every race: another release preparer can merge and push a newer Catalog between the check and the upload, and the older push then deletes the newer keys with their translations while its read-back passes. Each further guard narrowed the window without closing it.

## Decision drivers

- AC-01: a push removes no text from the service; every text of the Catalog other than its Unused entries is on the service afterwards.
- AC-09: a push never removes the Service translations stored under old keys.
- AC-17: Unused entries are never sent.
- Removing a key destroys its translations; it is rare (a release removes a few texts) and can wait for a person.

## Considered options

1. **Additive until the pull record is merged, exact after** — the first draft: decide from the pull record's commit and a fresh `origin/develop` whether a push may remove keys.
2. **Never remove** — every push uploads the Catalog's texts plus every key the service holds that the upload lacks, with the service's English unchanged; the report lists those kept keys, and a person removes the obsolete ones in the service's editor.

## Decision outcome

**Chosen:** option 2 — no push deletes a key it read from the service, whatever branch it runs from, so no check of `develop` is needed. The cost is a manual, occasional clean-up of keys the app no longer uses.

One race stays open: the service's source upload replaces a resource whole and takes no condition (no version or `If-Match`), so a key another push adds after this push read the service is not in the upload set and is removed with it. The push narrows that window to seconds by reading the source again right before the upload and stopping when it changed; the routine closes the rest by allowing one push at a time (TRANSLATION_SYNC.md §2 step 6). Closing it in code would take per-string uploads that never remove anything, a different upload path this decision does not take.

The rules:
- The push first downloads the service's English source of both resources into the run's throwaway folder (read-only on the service).
- The upload set is the Catalog's texts other than Unused entries, plus every service key that set lacks — a key only the service has, an Unused entry the service holds, the copy of a key in the resource its shape no longer belongs to — carrying the service's English unchanged. No Catalog text of an Unused entry is sent (AC-17); a key the Catalog sends keeps the Catalog's English.
- The push stops, sending nothing, when the Catalog on disk is not the one at `HEAD`: only committed texts reach the service.
- Right before the upload the push reads the service's English source again and stops, sending nothing, when it differs from the read the upload set was built from.
- A plural variable is part of a text's identity on the service (key and variable name): the push keeps the service's name of a whole plural, and stops, sending nothing, when its entry for a key would drop a variable the service holds for it.
- The push reports how many keys it added, updated, left the same and kept, per resource, and one `KEPT` line per kept key (TRANSLATION_SYNC.md §7).
- A person removes an obsolete key in the service's editor, after the backup of TRANSLATION_SYNC.md §2 (§5 there).

## Consequences

**Positive**
- No push removes a key it read from the service, from any branch, at any time; a push that sees another push's change stops.
- A push needs no remote, no fetch of `develop` and no mode; the pull record only tells an emptied service from one never pushed to.

**Negative**
- Translators also see obsolete texts until someone removes them by hand.
- Two pushes within seconds of each other can still remove the later-added keys of one; only the routine's one push at a time prevents it.
- An upload whose answer was lost (a 502/503/504, a broken connection, a timeout, Ctrl-C) can leave a job on the service that applies later and replaces the resource with that older upload; the push cannot see that job. The push then stops as uncertain and says so, and the routine holds every change of the service's English source until the service confirms the job finished (TRANSLATION_SYNC.md §5): every push, from the same commit too, since it reads the service again and keeps the keys only the service holds, a restore from the backup, and an edit in the service's editor. A submission the service answered 409, still processing another upload of the resource, holds the same, as does any error the push did not expect once its upload began and before both uploads were applied: each such `error:` line ends with the hold. A push that ended with no `error:` line at all (killed, crashed) holds too; every other `error:` line says what reached the service.
- A push from a branch whose pull is not merged still updates the English, and the pull record that would refuse a translation of the old English (AC-15) is then only on the unmerged branch: the routine forbids it, the code does not.
- A translation a Translator saves for the old English after the last pull and before the push is taken by the next pull; the pull directly before every push keeps that time short (TRANSLATION_SYNC.md §2).
- The push needs a read of the service's source before every upload, which adds time to the routine (within the routine's 5-minute budget).

## Links

- Related ADR: [0077](0077-take-the-wording-checks-reference-from-the-catalog-of-the-last-translation-pull.md) (writes the record)
- Feature summary: [docs/features/translation-sync/README.md](../features/translation-sync/README.md)
