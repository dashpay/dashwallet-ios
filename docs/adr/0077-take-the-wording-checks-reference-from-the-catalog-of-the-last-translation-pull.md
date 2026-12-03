# 0077 — Take the wording checks' reference from the Catalog of the last translation pull

- **Status:** Proposed
- **Date:** 2026-11-26
- **Deciders:** Roman Chornyi (owner), recorded with Claude during `design`
- **Amends:** [ADR-0072](0072-check-releases-through-the-key-map.md) — for release runs after the first translation pull.

## Context

Two repository checks compare the Catalog's wording with the Baseline, the lists as they were before the String Catalog move: the zero-loss check in release mode (`scripts/localization/zero_loss_check.py --release`, through the key map, ADR-0072) and the plural-form check (`DashWalletTests/Localization/PluralFidelityTests.swift`, whose expected forms `BaselinePluralForms.json` are written by `scripts/localization/baseline_plural_forms.py`). A translation pull deliberately changes wording: the first one adds or replaces about 3,000 translations in the shipped locales. Against the Baseline, every one of them is a finding. ADR-0072 rejected a list of accepted changes. This record proposes the amendment.

## Decision drivers

- AC-13: after a reviewed pull, both checks pass; a later change of any of those texts' wording that no pull brought makes each of them fail again.
- ADR-0072: there is no list of accepted changes; a finding is judged by hand.
- A pull loses no Local translation — measured by the pull's own before/after comparison, not by these checks.

## Considered options

1. **Move the reference to the Catalog of the last pull** — each pull that takes a translation or changes the fixture or the findings writes a record file; both checks take their reference wording from the Catalog as committed with that record.
2. **Keep the Baseline and add a list of accepted changes** — each pull appends every (key, locale, new wording) it brought to a committed list that both checks accept.

## Decision outcome

**Chosen:** option 1 — the translation pull writes `scripts/localization/LAST_TRANSLATION_PULL.md` (its summary) and regenerates `BaselinePluralForms.json` from the pulled Catalog; the zero-loss check's release mode reads its reference wording from the Catalog at the newest commit that changed that record. One reference, no list that grows by thousands of rows per pull, and no second source of truth next to the Baseline — the reason ADR-0072 gave for refusing a list.

The rules:
- No record on the branch: both checks keep the Baseline, exactly as ADR-0072 and the String Catalog move left them.
- A record on the branch: the reference is the Catalog at `git log -1 -- scripts/localization/LAST_TRANSLATION_PULL.md`, read key by key (identity mapping; the key map is no longer used for wording). Checks 1, 4, 5, 5b and 6 of `ZERO_LOSS_CHECK.md` compare with that commit instead of the Baseline commit.
- The pull's pull request carries the pulled Catalog, the record and the regenerated fixture together, so the reference and the Catalog never disagree in a commit that passed review. `develop` takes it as one squash commit, which then is the reference and holds whatever was merged meanwhile; so `origin/develop` is merged into the pull's branch, and the release check run again, immediately before the merge (TRANSLATION_SYNC.md §2).

## Consequences

**Positive**
- A reviewed pull leaves both checks green; a wording changed after the pull's commit is still found (counted phrases by both checks, plain texts by the release check).
- One file marks the pull for every reader: the push's additive rule (ADR-0078), the release check and the fixture generator.

**Negative**
- After the first pull, zero loss is proven against that pull, no longer against the String Catalog move's Baseline. The pull itself is guarded by its own before/after comparison (0 Local translations lost).
- The release check needs the history back to the commit that last changed the record: a shallow clone works when that commit is inside it, and stops with exit 2 when the cut removed it or the commit sits at the cut.

**Neutral**
- `ZERO_LOSS_CHECK.md`, `baseline_plural_forms.py` and the release-finding rules are updated in the feature's pull request; ADR-0072 stays as written for runs before the first pull.

## Links

- Related ADR: [0078](0078-push-additively-until-the-first-translation-pull-is-recorded.md) (reads the same record)
- Feature summary: [docs/features/translation-sync/README.md](../features/translation-sync/README.md)
