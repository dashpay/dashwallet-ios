# 0089 — Take pending from the SDK's reserved spends

- **Status:** Proposed
- **Date:** 2026-12-03
- **Deciders:** Roman Chornyi (owner), with Claude during the design pass. Becomes Accepted only on a non-author Reviewer's approval of the PR that carries it (ADR-0001 rule 3).

## Context

A submitted transfer can come back with an outcome nobody knows yet: Platform may have accepted it
or not. AC-10 requires that it is shown as pending in Internal Transfer and History, is never sent
again by the app, that new transfers spend only notes it does not hold, and that balances show what
is read. Spec §8 (owner: tech lead, due: design) asked what happens after a relaunch when the
outcome never arrives, whether there is a time limit, and what happens when the main identity
changes meanwhile. At the pin the SDK keeps a submitted spend's notes reserved in its store
(`shielded_pending_spends`), leaves them out of the read balance and out of new plans, and keeps
the reservation across relaunches until a sync settles the outcome. The prototype added its own
ten-minute window to count change «on its way».

## Decision drivers

- No double send — §1 quality goal 1, the invariant «one confirmation moves money at most once»; spec §6 NFR: 0 duplicate transfers across all QA runs.
- AC-10, AC-16; spec §6.1 abuse case «a second confirmation of a transfer whose outcome is unknown: refused while it is pending; the app never resends on its own».
- One source of truth per fact (fix-review-findings «consumers» axis).

## Considered options

1. **The SDK's reservation is the source** — pending = an activity row of this wallet whose spend is still reserved and whose outcome is not settled. No timer in the app, no resend; the app holds only an in-memory guard so one review submits at most once. Pending survives a relaunch and a change of the main identity; a later sync settles it as confirmed or rejected.
2. **The SDK's reservation plus a time limit** — as option 1, and after a limit (hours or blocks) the app shows «outcome unknown» instead of pending; nothing is sent and nothing is released.
3. **An app-owned ledger** — the app records each submitted transfer in its own table and blocks a repeat from it.

## Decision outcome

**Chosen:** option 1. The reservation already makes a second spend of the same notes impossible
and already survives a relaunch, so the app reads it rather than keeping a second copy that could
disagree (option 3, which also needs a migration and a wipe reset). Spec knows only pending
(AC-10); a time-limited «outcome unknown» (option 2) is a new state with no AC and needs proved
block time to be honest. On a change of the main identity the pending row stays in History with
its mark (AC-12 keeps existing rows); Internal Transfer marks a pending transfer only when it
spends from or pays into an account of the pair on screen. A pending transfer that a sync settles as
rejected leaves no row in History: History leaves its rows out when it is read, as for an immediate
rejection (AC-16); the app writes nothing to the SDK's rows.

## Consequences

**Positive**
- At most one send per confirmation by construction: reserved notes cannot be planned again, and the app has no retry path.
- No new storage and nothing to reset on wipe; a relaunch shows the same pending state.
- New transfers on the free notes stay possible, as AC-10 asks.

**Negative**
- If a sync never settles a spend, its notes stay reserved and its row stays pending with no end; the user cannot release them in the app (§11 risk, watched through the log).
- A pending transfer of an identity that stopped being the main one is visible only in History, not in Internal Transfer (spec §3 accepted risk).

**Neutral**
- If the SDK later releases reservations on its own, the app's view follows it without a change here.

## Amendment (2026-12-03, review)

The decision stands; how the app reads it changed. The pinned SDK (`7ffa0d2e0c`) exposes no Swift
API for `shielded_pending_spends`, so the app reads pending from the SDK's activity rows instead: a
Sent row (`kindTag` 3) of the open wallet with `status == 0` (Pending) and spent nullifiers. The
SDK settles that row's status on a later sync, as it releases the reservation. The pending mark,
the launch log line and History's mark read that row. When the SDK exposes the reserved spends,
read them directly. Recorded by review 2026-12-03 (T10).

## Amendment (2026-12-04, re-review of fix round 3)

A pending transfer that a sync settles as rejected is read like an immediate rejection: History
leaves its row out when the ownership check finds its other side, with the exceptions of the
ADR-0090 re-review amendment (AC-16). Recorded by the re-review of fix round 3 (U4); moved here from
the Decision outcome by the re-review of fix round 4 (V6).

## Amendment (2026-12-05, owner's decisions on the exploratory testnet run)

A pending transfer is one case of a wider hold. The exploratory run showed both balances one sync
pass behind after «Transfer done» and the form planning from them (findings E2, E3). Decided by the
owner:

- A transfer holds the balances it touches — its source account, and the account of the wallet it
  paid — while it is pending (the row this ADR reads) and after a confirmed outcome until a
  shielded sync has found its own outputs (its change, and what it paid into an account of the
  wallet) in the note store. A transfer rejected for certain, a row rebuilt from a sync, and a
  transfer with no own outputs hold nothing. Every display of a held balance says «Syncing» with no
  amount and nothing is planned from it; AC-10's «new transfers stay possible and spend only notes
  the pending one does not hold» no longer holds.
- One hold predicate, owned by the sync owner and read from the SDK's Sent rows and notes (fields
  the SDK already writes; no schema change, the same answer after a relaunch), is the choke point.
  It replaces Internal Transfer's Shielded-source-only hold, and the coordinator's sweep
  availability reads it. It covers every spend of Shielded or an identity account, the app's
  existing routes included (Send, unshield, withdraw, the other Internal Transfer pairs), and every
  display: More, Internal Transfer, Send and Home's Shielded row (AC-17).
- No time limit. A log line marks a hold's start and its end with its age. The sync passes the
  coordinator asks for 4, 12 and 24 s after an outcome only shorten the hold; they are not the rule.

## Links

- Feature summary (acceptance criteria): [identity-shielded](../features/identity-shielded/README.md) AC-10, AC-16, AC-17
- Related ADR: [0088 — Review and send the SDK's spend plan](0088-review-and-send-the-sdk-spend-plan.md), [0090 — Pair own-transfer rows by note commitments at read time](0090-pair-own-transfer-rows-by-note-commitments-at-read-time.md)
