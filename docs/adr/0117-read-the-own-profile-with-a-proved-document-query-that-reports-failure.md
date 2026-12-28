# 0117 — Read the own profile with a proved document query that reports failure

- **Status:** Proposed
- **Date:** 2026-12-05
- **Deciders:** Roman Chornyi (owner), with Claude during the design pass. Becomes Accepted only on a non-author Reviewer's approval of the PR that carries it (ADR-0001 rule 3).

## Context

My Profile's shielded-address section must show only what Platform holds at this opening's read,
and must say «Not known yet» when that read failed; the guard before a write reads the profile
again right before it and writes nothing when that read failed. The SDK's own path,
`ManagedPlatformWallet.syncDashPayProfiles()` followed by its cache (`getDashPayProfile(identityId:)`),
swallows a failed fetch: `DashPayView::sync_profiles` logs the error and returns `Ok(0)`, the same
answer as «nothing changed». After a failed sync the cache still holds an older profile and the app
cannot tell. The pinned SDK has no other own-profile read that throws.

## Decision drivers

- Truthful state: an unknown profile state is never shown as published or not published.
- No write on a stale read: nothing is written when the fresh read before the write fails.
- No Platform change for this step.
- Existing capability: the app already reads Platform documents with `SDK.documentList` (DashConnect, `IdentityVerifyService`, `UsernameMarketplaceService`), which runs `Document::fetch_many` (proof-verified) and throws on failure.

## Considered options

1. **Sync, then read the SDK's cache** — no new code; a failed fetch is indistinguishable from a successful one.
2. **A proved document query from the app** — `SDK.documentList` on the DashPay contract, type `profile`, `$ownerId == identity`; a thrown error or an answer of the wrong shape is a failed read, zero documents is «no profile». The app decodes the shielded property and checks it with `DashPayProfile.paymentAddressString(kind: .shielded, bytes:, network:)`.
3. **A new platform-wallet API** that throws on failure and refreshes the cache — the cleanest seam, but a Platform change and a pin move first.

## Decision outcome

**Chosen:** option 2, in `ProfileShieldedAddressReader`. Its rules:

- A thrown query, an answer without a documents array, more than one profile, or a shielded field
  that is neither base64 text nor an array of exact byte values (finite, integral, 0…255, not a
  boolean) is a failed read: `notKnown`, never «not published».
- Bytes the SDK does not read as a shielded address of the network read as no address, as the SDK's
  own profile normalization does.
- «Has other fields» counts every non-shielded property of DashPay v1–v4's profile, v4's
  `postQuantumPlatformPaymentAddress` included; a later contract version's new property must be
  added there.
- One read, with its checks, has 30 seconds from the moment it is asked for, on a monotonic clock.
  An answer that completes after that deadline is `notKnown`, however late the timer task ran; a
  cancelled caller resumes at once with `notKnown`, and the late answer is dropped.

Option 3 stays the follow-up: when platform-wallet offers a throwing own-profile read, the reader
swaps its one call.

## Consequences

**Positive**
- A failed or slow read is visible as such, and the guard writes nothing on it.
- The read is proof-verified.
- The opening read, the pre-write guard and the read back share one reader, so they cannot disagree.

**Negative**
- The app decodes the profile document's JSON itself; a schema change in a later DashPay contract version must be followed here.
- The SDK's profile cache is not refreshed by this read; Edit Profile still decides create-vs-update from that cache.
- Each read also fetches the contract inside `documentList`: one more round trip, inside the 30-second limit.

## Links

- Related ADRs: ADR-0074 (report from a failed lookup).
