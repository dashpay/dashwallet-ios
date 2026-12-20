# 0104 — Hold Identity Shielded state in one session-scoped store

- **Status:** Proposed
- **Date:** 2026-12-03
- **Deciders:** Roman Chornyi (owner), with Claude during the design pass. Becomes Accepted only on a non-author Reviewer's approval of the PR that carries it (ADR-0001 rule 3).

## Context

Three surfaces read the active identity's shielded account: More shows its balance or «syncing» /
«unknown» (AC-01, AC-02), Internal Transfer decides whether to offer it and how much can move
(AC-14), and History needs its account to tell an own transfer from a plain row (AC-13). Before any
read the account has to be prepared once per session (`prepareShieldedIdentityAddress`, which needs
the seed). Spec rules apply to every reader: a value from an earlier session or read is never shown,
an unknown balance is never 0, and a wipe, a network switch or a change of the active identity drops
the read (CONTEXT «session»). Today the app reads shielded account 0 only, in
`PlatformAddressSyncCoordinator` (`:328`), and Internal Transfer and Send each copy that sink.

## Decision drivers

- Exactness and a truthful balance — §1 quality goal 2; AC-02 «an unknown balance is never shown as zero».
- First-session balance — §1 quality goal 3; spec §6 NFR: ≤ 1 finished shielded sync pass after the active identity becomes known.
- The scope reset on wipe, network switch and identity change must hold for every reader (AC-05).
- `CLAUDE.md` guardrail 4: a new shared object needs a reason and a seam; guardrail 3: unknown is modelled as unknown.

## Considered options

1. **One session-scoped store** — a `@MainActor` `ObservableObject` prepares the account, reads its balance from `localShieldedBalanceSnapshot` after each finished sync pass, publishes `noIdentity` / `syncing` / `unknown` / `available(amount)` — only for a balance the SDK scanned in this session (source `scannedThisSession`; `restored` stays `syncing`, `noHistory` or a failed read is `unknown`) — binds each result to its scope (wallet, network, identity, SDK manager instance) and drops it when the scope changes. Owned by the shielded sync owner and injected into the screens' ViewModels.
2. **Each screen reads for itself** — More, Internal Transfer and History each read the SDK snapshot in their own ViewModel; only a pure «snapshot → state» function is shared.

## Decision outcome

**Chosen:** option 1. The preparation must happen once per session anyway, so some object holds
that fact; making it the only reader puts the session rules and the scope reset in one place
instead of three, which is the sibling-site class reviewers keep finding. The prototype ran this
shape (`IdentityShieldedAccount`, owned by `PlatformAddressSyncCoordinator`) and showed what
option 2 costs: a screen with its own read mixed two identities' balances for one turn after a
switch.

## Consequences

**Positive**
- One place enforces «never an earlier value, never 0 for unknown» and the scope reset; each reader only maps the published state.
- The state machine is testable without the FFI: the SDK calls are injected.
- The log line that marks the identity becoming known and the one that marks its first read (spec §6 NFR measurement) come from one object.

**Negative**
- Another long-lived shared object next to `PlatformAddressSyncCoordinator.shared`. It is reached through its owner and injected into ViewModels, not a new `static let shared` (guardrail 4).
- Every reader depends on the store's lifecycle: a store that is not reset on a boundary shows stale data on every screen at once.

**Neutral**
- Holds the active identity only (spec §3); a later need to show several identities' accounts would turn the single state into a map keyed by identity.

## Amendment (2026-12-04, full review)

- The store prepares the account when its scope is set, not only at the end of a sync pass, so the
  next pass scans it and the first read can come after one pass (NFR first-session balance; G4). A
  preparation the SDK refuses before the wallet's shielded bind changes nothing; the pass end
  prepares again.
- The SDK's `noHistory` source (keys bound, no completed scan) is `syncing`, not `unknown`: it is
  «not read yet in this session» (AC-02; G5). `unknown` stays for a missing account and a failed
  read or preparation. A busy store (read up to three times) and a read the SDK cancelled (Clear,
  stop, a failed bind, whose owner applies the outcome) are not failed reads: the last state stays
  and the next pass end reads again (the SDK's `localShieldedBalanceSnapshot` contract; owner,
  2026-12-20). Busy has no error type of its own yet (dashpay/platform#7213), so every
  `walletOperation` from the read or the preparation counts as busy; since a lasting failure comes
  with the same error, three pass ends in a row that kept the state on it turn the card `unknown`
  (a crossed bind and a cancelled read do not count).
- One pass-end read runs at a time, and a scope epoch drops a result of an earlier scope session,
  also after the scope went away and came back equal: a newer read is never replaced by an older one.

## Amendment (2026-12-05, owner's decisions on the exploratory testnet run)

- While a transfer that touches the identity's account is pending, or confirmed and awaiting scan
  (its own outputs are not all in the note store yet), the store publishes `syncing`, never the
  amount read before the transfer; when the hold ends it reads the balance again (AC-02, AC-06,
  AC-17; run finding E2). The store does not decide the hold: it maps the one hold predicate the
  sync owner publishes (ADR-0107 amendment of 2026-12-05).
- After it prepares the account the store asks the sync owner for a pass, and the first-read line
  counts only passes that started after the identity became known; a pass already running then
  does not count (NFR first-session balance; run finding E1).
- The decision stands: the store still holds the active identity's account only. Shielded's
  displays read the same predicate from the sync owner, not from this store.

## Amendment (2026-12-08, owner's manual run of a later feature)

- The store publishes a fifth state, `held(expected:)`: while the hold predicate holds the identity's
  account, the balance read while held plus the hold's missing credits (what the transfer's own
  outputs still have to bring to the account). The store stays `syncing` with no amount while either
  part is not known.
- Only a read that started while held counts (a hold generation changes at each hold start and end
  and each scope); a held read that is not a balance clears the held read, so an older figure never
  comes back. The missing credits come from the sync owner's published hold read, which gives a
  figure only two completed shielded sync passes after a check first saw the newest holding row.
- `held(expected:)` is not spendable: Internal Transfer and Send treat it as `syncing`. The decision
  stands.

## Links

- Feature summary (acceptance criteria): [identity-shielded](../features/identity-shielded/README.md) AC-01, AC-02, AC-03, AC-04, AC-05, AC-14, AC-17
- Related ADR: [0105 — Add Identity Shielded as a transfer endpoint outside ChainNetwork](0105-add-identity-shielded-as-a-transfer-endpoint-outside-chainnetwork.md), [0108 — Pair own-transfer rows by note commitments at read time](0108-pair-own-transfer-rows-by-note-commitments-at-read-time.md); [0014 — Split voting state into a shared store and per-screen view models](0014-split-voting-state-into-a-shared-store-and-per-screen-view-models.md)
