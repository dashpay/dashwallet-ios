# 0085 — Choose a failure line's level by its origin

- **Status:** Proposed
- **Date:** 2026-11-28
- **Deciders:** romchornyi (author)
- **Supersedes in part:** [0084](0084-write-transient-failures-as-async-warnings.md): its last negative consequence, "checked by review against a hand-kept list, not by a tool". The decision of 0084 (warning = async, error = sync; one warning per results page) stands.

## Context

ADR-0084 tied AC-06 to a hand-kept list of warning paths. A review found failure lines that were on no list: five swap failure lines written as warnings, a failed swap submit among them, and legacy `DWLogger.log` failure lines (async info) next to AppLogger `.error` siblings in the same functions. An independent scan then found about 55 failure lines across the app with the same question. A list cannot answer it for a line nobody added, and it does not say which way a shared function goes when both a user action and a refresh reach it.

## Decision drivers

- AC-06: a failure that may precede a crash is on disk before the logger returns; a repeating one does not hold up its caller.
- The level of a shared code path (a quote fetch reached from Submit and from a refresh) depends on the caller, not on the function.
- Owner decisions: a failed swap submit is an error; the fix covers every failure line in the app, not only the converted ones.

## Considered options

1. **Level by origin, pinned by a per-site test.** A failure of an action the user started (pay, submit, retry, confirm, register, vote, sweep, move funds, add or remove a wallet, network switch, store reset) is `.error`. A failure on a repeating, background or best-effort path (refresh, poll, typing check, cleanup retried later) is `.warning`. A shared path takes its origin from the caller as an explicit parameter. A test table in `AppLoggerTests` names the failure lines of user actions, the data-access lines and the background lines whose level was in doubt, each with its level.
2. **Keep the hand-kept warning list** and add the sites the review found. *(Rejected: the list missed lines once, and it has no answer for shared paths.)*

## Decision outcome

**Chosen:** Option 1. AC-06's check becomes the origin rule plus the test table (`testFailureLinesUseTheLevelOfTheirOrigin`, and behavioural tests for the swap quote path). Exempt: Marker lines (AC-08), which stay async info on `DWLogger`; and guard refusals or expected verdicts (a PIN cancel, a refused input, a vote the rule refused: the voting ended or closed, no votes left), which are not failures and stay info.

## Consequences

**Positive**
- A user-started failure line is on disk before a crash that may follow it.
- A listed failure line that changes to the wrong level fails a test instead of waiting for review.

**Negative**
- The test table checks the call written next to a fixed fragment of each line. A new failure line, or one not in the table, is still a review judgment.
- `SwapProvider.fetchQuote` gains an `origin` parameter, so every provider and fake passes one.

**Neutral**
- The tags of tagged families (`WALLETOP`, `NETSWITCH`, `STORE-RESET`, `COINJOIN-SHIELD`, `COMBINE-COINS`) stay in the text, so a search on the tag still finds the line after its level prefix (AC-09).

## Links

- Feature summary: [raw-error-logs](../features/raw-error-logs/README.md), which lists the acceptance criteria (AC-…)
- Related ADRs: [0081](0081-render-errors-at-the-call-site-through-applogger.md), [0082](0082-write-error-detail-only-as-codes.md), [0083](0083-enforce-with-swiftlint-regex-rules-and-a-pre-merge-rescan.md), [0084](0084-write-transient-failures-as-async-warnings.md)
