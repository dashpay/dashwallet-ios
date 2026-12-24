# 0108 — Pair own-transfer rows by note commitments at read time

- **Status:** Proposed
- **Date:** 2026-12-03
- **Deciders:** Roman Chornyi (owner), with Claude during the design pass. Becomes Accepted only on a non-author Reviewer's approval of the PR that carries it (ADR-0001 rule 3).

## Context

The SDK records a transfer from Shielded to Identity Shielded as two unrelated activity rows: a
Sent row on account 0 and a Received row on the identity's account, each with its own entry id,
because each account sees different output notes (prototype run notes, 2026-12-01). History must
show an own transfer as one row named by both balances, with the amount and, separately, the fee
(AC-11); a payment by someone else is never merged (AC-12); a row whose other side is not known to
be the wallet's stays a plain row, becomes an own-transfer row once the app learns that side is
Shielded or the active identity's Identity Shielded, and merged rows stay merged (AC-13). History
rows are built in `SwiftDashSDKWalletSource.fetchShieldedActivity` from the SDK's SwiftData
`PersistentShieldedActivity`.

## Decision drivers

- AC-11, AC-12, AC-13; spec §2 goal «History tells an own transfer from a payment by someone else».
- The SDK's activity store is the only record of shielded activity; the app adds no second copy unless it must.
- Testability: the pairing rule must be checkable without the FFI.

## Considered options

1. **Pair at read time** — when History is built, a Received row whose note commitments are all among the notes of one Sent row of another account of the same wallet is hidden, and that Sent row becomes the own-transfer row «Shielded → Identity Shielded» or the reverse. While the received side is not scanned yet, the Sent row's recipient is checked against the active identity's account with `isOwnShieldedAddress(account:)` (answers cached per wallet, network, account and address). Nothing is stored.
2. **Store the pairing** — the first time a pair is found, the app writes «Sent X is Received Y» into its own table and History reads it from there.

## Decision outcome

**Chosen:** option 1. A payment by someone else can never pair, because its notes are not among
any of this wallet's Sent notes, so AC-12 holds by construction. A pair found from note
commitments does not depend on which identity is active, so a merged row stays merged after a
switch (AC-13) without a stored flag. Option 2 adds a migration, a reset on wipe and network
switch, and a second record that keeps a wrong pairing forever.

## Consequences

**Positive**
- No migration and no new storage; the rule is a pure function over the SDK's rows plus an injected ownership answer.
- Works for rows rebuilt from a sync: History shows the fee the SDK recovered for such a row, and «not known» only when the SDK could not recover it (AC-11).

**Negative**
- Every History build pays for the pairing and, for unpaired Sent rows, an ownership query; the cache keeps the cost to one query per address.
- The ownership cache is the one SDK read about the identity's account outside the store (ADR-0104); it is keyed and dropped by scope.
- Before the identity's account is prepared in the session, its rows read as plain rows; History reloads when the store (ADR-0104) reports the account available.

**Neutral**
- A row whose other side is a non-active identity's account stays a plain row unless its received half is scanned and pairs (AC-13).

## Amendment (2026-12-03, review)

- The ownership fallback asks both directions: a Sent row of Shielded asks whether the active
  identity's account owns the recipient, and a Sent row of the active identity's account asks
  whether Shielded (account 0) owns it (AC-13).
- Commitment pairing joins two rows only when exactly one of them is Shielded's (account 0); a
  transfer between two identity accounts is not an own transfer.
- A failed Sent row is left out of History only when the ownership check finds the recipient (a
  rejected own transfer, AC-16); a failed payment to anyone else stays listed, as before.
- History asks a read's ownership questions in one call, each question once.

Recorded by review 2026-12-03 (T11, F1, F10, F11).

Re-review 2026-12-03 (R3, R7):

- A failed Sent row asks its own questions whichever identity is main: a row of Shielded asks every
  identity account the read holds rows of, plus the active one; a row of an identity account asks
  Shielded. An identity account that is neither active nor holds a row in the read is not asked,
  and an account the SDK has not bound this session answers unknown: such a row stays listed.
- The ownership check is asked of the wallet History reads (wallet id, network, manager), with or
  without an Identity Shielded scope, so a rejected own transfer is left out at launch and while the
  wallet has no main identity too (re-review of fix round 2, S1). The rows that stay listed are
  accepted by the owner as an exception to AC-16 (spec §5 AC-16).
- An unknown answer or an SDK error is kept until the next sync pass (the coordinator's count of
  account-0 passes, identity or not), so the rebuilds of one pass
  ask nothing again; a known answer is kept for the scope. It is asked again, and History reads
  again, at the first event that can answer it: the identity's account is prepared (the store turns
  available) or the scope changes, a sync pass completes while a question is unanswered, or the
  wallet's identity accounts change (2026-12-20, #1598 self-review). The wallet's identity accounts
  are recorded with or without an active identity: the bind scans every identity account of the
  wallet.
- The cache is keyed by account and address, so the Consequences' «one query per address» reads
  «one query per address and account per wallet scope»: a failed row of Shielded asks one question
  per identity account (re-review of fix round 5).

## Amendment (2026-12-04, full review)

- Every unpaired Sent row asks the same ownership questions, failed or not: a row of Shielded asks
  every identity account of the read, of the wallet's registered identities and of the active
  identity; a row of an identity account asks Shielded (G3). A transfer merged by the ownership
  answer stays one row after the main identity changes, also while its received half is not
  scanned. The Consequence «a row whose other side is a non-active identity's account stays a
  plain row» no longer holds: AC-13 was amended with the owner.
- The two rows of an own transfer may have their own entry ids or share one; the read handles both
  (the Context's «each with its own entry id» is the prototype's observation, not a rule; G11 a).

## Amendment (2026-12-21, review of #1598)

- A row's identity in the pairing is its entry id and account together: rows of different accounts
  can share an entry id, and only the rows that paired are folded.
- The SDK can fold several payments of one sync chunk into one Sent row rebuilt by a sync (its
  `createdAtMs` is 0), with the sum of the payments as its amount and the first recipient as its
  counterparty. So a Sent row pairs only when the Received rows whose notes it holds add up to its
  whole amount, and then with all of them (two own transfers folded into one row pair with both
  received rows); otherwise all stay listed. A rebuilt Sent row is not asked the ownership questions:
  an owned first recipient does not make its amount an own transfer. It stays a plain row until its
  received halves are scanned and pair. A row the SDK recorded when it was sent holds one payment and
  keeps the fallback. This replaces, for rebuilt rows, the 2026-12-04 amendment's «every unpaired Sent
  row asks the same ownership questions» and its merge by the ownership answer while the received half
  is not scanned, and narrows the Positive consequence «works for rows rebuilt from a sync» to rows
  whose received halves are scanned.
- The amount the pairing compares and the own-transfer row shows is the one History shows for the
  row: the stored amount, or the sum of its notes when the SDK stored 0.

## Links

- Feature summary (acceptance criteria): [identity-shielded](../features/identity-shielded/README.md) AC-11, AC-12, AC-13
- Related ADR: [0104 — Hold Identity Shielded state in one session-scoped store](0104-hold-identity-shielded-state-in-one-session-scoped-store.md), [0107 — Take pending from the SDK's reserved spends](0107-take-pending-from-the-sdks-reserved-spends.md)
