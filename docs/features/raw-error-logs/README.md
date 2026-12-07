# Raw error logs: every failure line reaches the log export, as an error summary

**Owner:** romchornyi · Introduced in [#1306](https://github.com/dashpay/dashwallet-ios/pull/1306) · Issue [#1302](https://github.com/dashpay/dashwallet-ios/issues/1302) · Follows [shareable app logs](../shareable-app-logs/README.md)

## Why

#1303 set the rule that an exported error is written as its type, case and code, never its text.
It left two kinds of lines behind: 49 places wrote only to the developer
console, so the failures they reported, mostly database errors, never reached the log export; and
about 75 lines wrote an error's message or a server's reply, which can quote addresses, transaction
ids, file paths or request values.

## What changed

- **No console-only lines.** Failures that only `print()` reported are in the log export. Request
  sizes, the database location, rates and test-merchant seeding are debug lines, which only
  developer builds write. The clock-skew line of mixing is an info line, on every build.
- **Errors as codes.** Converted lines write the error through `AppLogger`
  ([ADR-0081](../../adr/0081-render-errors-at-the-call-site-through-applogger.md)), whose summary also
  carries an integer `code` or `statusCode` from the error's payload, so SQLite and HTTP failures
  stay apart. Detail that arrives as text becomes a known key, a short plain code or a length
  ([ADR-0082](../../adr/0082-write-error-detail-only-as-codes.md)): swap provider replies, the avatar
  upload, the Uphold card and address calls, the BIP70 trust failure, the testnet faucet. The HTTP
  debug line names the endpoint case, not its path.
- **Identifiers stay.** A transaction id, deposit address, username or card id on a converted line
  is as visible as it was. Wallet, identity and contact ids are written as their 8-character prefix.
- **Level by origin.** A failure of something the user started is an `ERROR`, written before the
  call returns. A failure of a poll, refresh or other background work is a `WARNING`, written
  without holding up the caller ([ADR-0084](../../adr/0084-write-transient-failures-as-async-warnings.md),
  [ADR-0085](../../adr/0085-choose-a-failure-level-by-its-origin.md)). A path reached both ways takes its
  caller's level. A cancelled PIN, a refused input or a vote the rule refused (the voting ended or
  closed, no votes left, a vote Platform already holds) is an info line.
- **One line per page.** Gift-card providers that fail to load write one warning per results page,
  with the number of merchants and the first error.
- **A check for new lines.** The SwiftLint rules `no_print` and `no_raw_error_log` fail the app
  build next to `no_os_logger`
  ([ADR-0083](../../adr/0083-enforce-with-swiftlint-regex-rules-and-a-pre-merge-rescan.md)).

## Acceptance criteria

- **AC-01** A failed database query leaves a failure line naming the operation and the error summary.
- **AC-02** A failure line's error field holds only a summary, a known key, a short code or a length.
- **AC-03** Identifiers on converted lines keep their visibility, except the 8-character prefixes.
- **AC-04** A release build's log export holds no diagnostic line.
- **AC-05** Gift-card provider failures write one warning per results page.
- **AC-06** A user-started failure is an error; a background one is a warning.
- **AC-07** The source check fails on a console-only call and on the listed raw-error forms.
- **AC-08** The marker lines (`SHIELD-TX-REFRESH`, `LOCK-RETRY`, identity recovery) keep their tag and
  place; their error is a summary.
- **AC-09** A search on a moved line's wording or identifiers still finds it.
- **AC-10** The clock-skew line is on every build, with the skew and the source of the time.

## Operational notes

- No migration, no feature flag, no setting. Rollback is a revert.
- **Support searches.** Moved lines gain a level (`ERROR`, `WARNING`) and a category before the same
  wording. A search on an error's old text stops matching, and the swap lines' `raw:` is now `code:`.
- A provider message without a known key is written as its length; an app developer adds the key in
  `SwapKitErrorCopy`.

## Limits

- `no_print` and `no_raw_error_log` run in the app target's build phase, which skips them when
  SwiftLint is not installed; CI runs only `no_os_logger`. They cover the forms AC-07 lists; a raw
  error under another name or in a call split across lines is left to review.
- Log files written before this change are not rewritten; they age out with the rolling files.
- A refused broadcast, a broadcast whose outcome is unknown and an asset-lock retry keep the detail
  [ADR-0061](../../adr/0061-write-every-logged-error-as-a-type-case-and-code-summary.md) allows.
  Its text names only a refusal, so the unknown outcome needs a follow-up there.
