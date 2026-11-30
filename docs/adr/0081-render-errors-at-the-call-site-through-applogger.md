# 0081 — Render errors at the call site through AppLogger

- **Status:** Proposed
- **Date:** 2026-11-27
- **Deciders:** romchornyi (author)

## Context

About 75 log lines wrote an error's message or a server's reply into the Log export, and 49 places wrote only to the developer console. #1303 set the rule that an exported error is written as its Error summary and added `AppLogger`, a Swift facade that writes through `DWLogger` and renders an interpolated `Error` as `AppLogMessage.errorSummary(_:)`. This feature has to decide where, on each of those ~125 lines, the error turns into its summary. The choice touches every module that logs a failure.

## Decision drivers

- lines writing Raw error text in app sources — 0 at merge of PR #1306.
- redaction at the point where the legacy logger writes a finished line is out, because the error can no longer be told apart from the rest of the string (issue #1302).
- AC-03: every other value on the line keeps its visibility.
- AC-08: Marker lines keep their tag and their place on the legacy logger.
- `AppLogger` and `errorSummary` already exist (#1303); no new logging infrastructure.

## Considered options

1. **Convert the line to `AppLogger` and interpolate the error** — the typed interpolation (`some Error`, and `(some Error)?` added here) renders the summary; Marker lines stay on `DWLogger` and call `AppLogMessage.errorSummary(_:)` where the error is captured.
2. **Keep every line on `DWLogger` and wrap each error in `AppLogMessage.errorSummary(_:)` by hand** — no level or privacy change per line; each site must remember the helper.
3. **Redact in the `DWLogger` sink** — scrub the finished string before the file logger writes it. *(Rejected earlier: issue #1302.)*

## Decision outcome

**Chosen:** Option 1. The error stays a typed value until the logger renders it, so the compiler picks the safe overload and a developer cannot forget a helper on an `AppLogger` line. It also gives each line a real level (needed by ADR-0084) and an explicit privacy marker per value (needed by AC-03). Option 3 cannot work on a finished string. Option 2 keeps the forgettable step on every line and leaves levels as they were; it survives only for the Marker lines, where moving the line would change what support searches for.

## Consequences

**Positive**
- An `AppLogger` line cannot write Raw error text through `\(error)`; the only way is to turn the error into a `String` first.
- Lines gain a level prefix and a category, so warnings and errors are told apart in the export.

**Negative**
- A line written straight to `DWLogger` with a string is not protected by the type system; only the lint rule (ADR-0083) and review catch it.
- Converted lines change their prefix; a support search on the old error text stops matching (AC-09, expected).

**Neutral**
- Two ways of writing the summary coexist: interpolation on `AppLogger` lines, `errorSummary(_:)` on Marker lines.

## Links

- Feature summary: [raw-error-logs](../features/raw-error-logs/README.md), which lists the acceptance criteria (AC-…)
- Related ADRs: [0082](0082-write-error-detail-only-as-codes.md), [0083](0083-enforce-with-swiftlint-regex-rules-and-a-pre-merge-rescan.md), [0084](0084-write-transient-failures-as-async-warnings.md), [0085](0085-choose-a-failure-level-by-its-origin.md)
