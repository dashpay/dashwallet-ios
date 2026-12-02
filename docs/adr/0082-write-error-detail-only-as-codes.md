# 0082 — Write error detail only as codes

- **Status:** Accepted
- **Date:** 2026-11-27
- **Deciders:** romchornyi (author)

## Context

A type and a case name alone often cannot tell two failures apart: every SQLite failure is the same case, every failed HTTP call the same Moya error. Some failure detail does not arrive as an `Error` at all: swap providers return error strings, the CrowdNode withdrawal and signed-email flows log a server status string before it becomes an error, and the avatar upload logs the response body. Any of these can quote addresses, transaction ids, file paths or request values. The feature needs one rule for what detail may reach the Log export, applied by every error type and every string source.

## Decision drivers

- 0 lines writing Raw error text at merge of PR #1306, including the avatar upload, CrowdNode withdrawal and signed-email sinks. *(CrowdNode was removed on develop, #1268, with its sinks.)*
- AC-02: the error field holds only the Error summary, a known stable key, a short plain-identifier code, or the text's length.
- Abuse cases: server echo in an error reply; response body on a failed avatar upload; error text built upstream of the sanitized log; file paths in database errors.
- the Support engineer must still tell failures apart.

## Considered options

1. **Codes only** — an `Error` adds the integer `code` / `statusCode` its enum payload carries (SQLite result code, HTTP status); a non-`Error` string becomes a known stable key, its leading token when that is 1–30 ASCII letters or `_`, or `<text, N chars>`; a server status string becomes an allowlisted status class; a response body is never logged.
2. **Type and case only** — drop every payload detail and every string. *(The form #1303 shipped; rejected in PR #1306 pass 6, and the summary now includes payload codes.)*
3. **Pattern scrubber** — keep the text, replace what looks like an address, a txid or a path with a placeholder. *(Rejected earlier: the #1303 rule "never its text"; AC-02 records it.)*

## Decision outcome

**Chosen:** Option 1. A code, a key or a length cannot quote request data, and it is enough to tell failures apart (SQLite 5 vs 11, HTTP 401 vs 500, `noRoutesFound` vs `mayaNotEnoughForFees`). Option 2 loses that distinction, which support needs. Option 3 has to know every shape a secret can take (paths, request values, emails, provider-specific ids) and fails open when it meets a new one.

## Consequences

**Positive**
- The rule is closed: a value is either a code-like token or it is not written.
- Payload codes come from reflection (`Mirror`), so a new error type with a `code` / `statusCode` integer gets them without code changes.

**Negative**
- A provider message the app has no key for shows only as its length; an App developer adds the key in `SwapKitErrorCopy`.
- An error whose code lives under another label, or as a string, contributes only its type and case.
- The avatar-upload, CrowdNode withdrawal and signed-email forms are decided here but not built yet; they are fixed in PR #1306 before merge, each with a sentinel test. *(Since: the avatar form is built, with its test; the CrowdNode forms are n/a, removed on develop, #1268.)*

**Neutral**
- A typed error code through the swap quote result would replace the string mapping; that refactor is out of scope.

## Links

- Feature summary: [raw-error-logs](../features/raw-error-logs/README.md), which lists the acceptance criteria (AC-…)
- Related ADRs: [0081](0081-render-errors-at-the-call-site-through-applogger.md), [0083](0083-enforce-with-swiftlint-regex-rules-and-a-pre-merge-rescan.md), [0084](0084-write-transient-failures-as-async-warnings.md), [0085](0085-choose-a-failure-level-by-its-origin.md)
