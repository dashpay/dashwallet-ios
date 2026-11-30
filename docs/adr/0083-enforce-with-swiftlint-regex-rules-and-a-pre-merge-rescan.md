# 0083 — Enforce with SwiftLint regex rules and a pre-merge rescan

- **Status:** Proposed
- **Date:** 2026-11-27
- **Deciders:** romchornyi (author)

## Context

Nothing stopped a new `print` or a new raw-error log line before this change, which is how the 49 console-only lines and the ~75 raw-error lines accumulated. The repo already has SwiftLint with custom rules (`no_os_logger`), run by the app target's build phase. Two rules must hold after merge: every failure reaches the Log export, and an error is written only as its Error summary.

## Decision drivers

- AC-07: the source check fails on a console-only call (`print`, `debugPrint`, `dump`, `NSLog`, `os_log`, `os.Logger`) or a single-line legacy-logger call that writes an error held in an error-named variable, anywhere under `DashWallet/Sources`, and names the broken rule.
- console-only output — 0 occurrences, measured by the SwiftLint build phase; CI runs only `no_os_logger`.
- SwiftLint is the repo's existing source-check tool.

## Considered options

1. **SwiftLint custom regex rules plus a call-aware rescan before merge** — `no_print` (`print`, `Swift.print`, `debugPrint`, `dump`; scoped to `DashWallet/Sources` because the watch extension, UI tests and scripts still print) and `no_raw_error_log` (`DWLogger.log*` with `.localizedDescription`, `String(describing:|reflecting:)` of an error-named variable, or `\(error)` / `\(err)`); the PR author rescans every logger call, multi-line included, before merge.
2. **A SwiftSyntax-based checker** — a small tool that reads the syntax tree, follows multi-line calls and checks the interpolated value's type, run as a build plugin or a CI job. *(Rejected earlier: the owner chose SwiftLint custom rules.)*

## Decision outcome

**Chosen:** Option 1. It reuses the tool and build phase the repo already has, fails during an ordinary build, and names the rule in its message. The cases a single-line regex misses (a raw error under another name, a call split across lines) are few in this codebase and are covered by the rescan for this PR. Option 2 would catch them but adds a new tool to build and maintain, for a gap the rescan already closes at merge.

## Consequences

**Positive**
- A new `print` or a new single-line raw-error `DWLogger` call fails the build on any machine with SwiftLint installed.
- The rule messages say what to use instead (`AppLogger`, `errorSummary`).

**Negative**
- The regex is a heuristic: a raw error under another variable name, or a multi-line call, passes the check after merge.
- `no_print` and `no_raw_error_log` run only in the build phase, which skips with a warning when SwiftLint is not installed (CI runs only `no_os_logger`), so a violation can reach a PR.
- An intentional non-`Error` code string in a variable named as an error, on a `DWLogger` line, needs a `swiftlint:disable:next`. (Since: no line has one; `SwapConvertViewModel` writes its code through `AppLogger`.)

**Neutral**
- Moving to a syntax-aware checker later replaces the two rules without touching the converted call sites.

## Links

- Feature summary: [raw-error-logs](../features/raw-error-logs/README.md), which lists the acceptance criteria (AC-…)
- Related ADRs: [0081](0081-render-errors-at-the-call-site-through-applogger.md), [0082](0082-write-error-detail-only-as-codes.md), [0084](0084-write-transient-failures-as-async-warnings.md), [0085](0085-choose-a-failure-level-by-its-origin.md)
