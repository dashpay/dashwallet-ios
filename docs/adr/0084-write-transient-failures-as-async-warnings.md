# 0084 — Write transient failures as async warnings

- **Status:** Accepted
- **Date:** 2026-11-27
- **Deciders:** romchornyi (author)

## Context

Converting console-only and raw-error lines to `AppLogger` gives each one a level. `AppLogger.error` writes synchronously through `DWLogger.logError` so the line is on disk before a crash that may follow; `warning` writes asynchronously. Some converted lines sit on repeating paths (network polls, fallbacks, background refresh, database queries during the database swap, gift-card enrichment per merchant). Writing those synchronously would hold up the caller on every repetition, and writing one per iteration would flood the Log export.

## Decision drivers

- repeating and transient failures written synchronously — 0; repeating failure volume (gift-card enrichment) — ≤ 1 line per results page.
- AC-05, AC-06: the warning paths are the ones; every other failure is an error, written before the logger returns. *(Superseded in part by [0085](0085-choose-a-failure-level-by-its-origin.md): the level now follows the failure's origin, not this list.)*
- `DWLogger` (CocoaLumberjack) already writes errors synchronously and other levels asynchronously.

## Considered options

1. **Level carries the meaning and the write mode** — a Transient failure on a repeating path is a `.warning` (async); every other failure is an `.error` (sync); a loop over a results page counts its failures and writes one warning with the count and the first Error summary.
2. **Errors everywhere, with rate limiting in `AppLogger`** — keep `.error`, and let the logger drop or merge repeats of the same line within a time window. *(Rejected earlier: owner decision 2026-11-03.)*

## Decision outcome

**Chosen:** Option 1. It uses the write modes `DWLogger` already has, needs no new state in the logger, and keeps every occurrence visible (only the per-page loop aggregates, by count). Option 2 adds shared mutable state to every log call, and a merge window can hide the one occurrence that differs, while each repeat still blocks the caller until the limiter decides.

## Consequences

**Positive**
- No converted line on a repeating path blocks its caller.
- The gift-card enrichment loop writes at most one failure line per results page, plus one for a missing database connection.

**Negative**
- A poll still writes one line per tick per failing item (swap order polling), as before the change; volume is bounded by the poll rate, not by the logger.
- An async warning written just before a crash may not reach the file.
- A failure on a Marker line is the exception: it stays an async `DWLogger.log` info line so its tag and place are unchanged (AC-08).
- Which path is transient is a per-line judgment, checked by review against a hand-kept list, not by a tool. *(Superseded in part by [0085](0085-choose-a-failure-level-by-its-origin.md): the origin rule plus `testFailureLinesUseTheLevelOfTheirOrigin`.)*

**Neutral**
- Adding rate limiting later is possible inside `AppLogger` without changing call sites.

## Links

- Feature summary: [raw-error-logs](../features/raw-error-logs/README.md), which lists the acceptance criteria (AC-…)
- Related ADRs: [0081](0081-render-errors-at-the-call-site-through-applogger.md), [0082](0082-write-error-detail-only-as-codes.md), [0083](0083-enforce-with-swiftlint-regex-rules-and-a-pre-merge-rescan.md), [0085](0085-choose-a-failure-level-by-its-origin.md)
