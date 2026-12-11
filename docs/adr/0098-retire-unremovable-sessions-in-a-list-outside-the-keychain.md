# 0098 — Retire unremovable CardsRelay sessions in a list outside the Keychain

- **Status:** Proposed
- **Date:** 2026-12-10
- **Deciders:** romchornyi (ADR author)

## Context

A session the wallet user signed out of, or of a removed or wiped wallet, must never be used again, also
after a relaunch and after the same wallet is restored, and the wallet retries its removal at each launch
(spec AC-11, AC-12, clarify 2026-12-10). The MO-1198 client guarantees «never used again» for the current
app run only (in memory). A Keychain delete fails mostly when the Keychain cannot be used (for example
while the device is locked), and then any other Keychain write fails too. Keychain items also outlive an
uninstall of the app, while its UserDefaults do not.

## Decision drivers

- Spec AC-11, AC-12: never used again after a failed removal, across relaunches and restores; removal retried at each launch.
- Spec §6.1 abuse cases: a failed removal after sign-out or wipe.
- ADR-0097: one item per wallet and network with a random record id.

## Considered options

1. **A «retired» list of record ids in UserDefaults** — a failed removal adds the item's record id; `load`
   treats a retired item as absent and deletes it again; launch sweeps the list; a first launch of a new
   install deletes every CardsRelay item.
2. **A mark inside the Keychain** — overwrite the item with an «ended» mark, or add a tombstone item, when
   the delete fails.

## Decision outcome

**Chosen:** Option 1. A UserDefaults write does not fail for the reason a Keychain delete fails, so the
retirement is recorded exactly when it is needed; the list holds no secret (random ids only). Option 2
fails in the same moment as the delete it backs up, so it protects no better than the client's in-memory
state.

Rules:

- The list survives a wallet removal and a full wipe (the wiper clears only the keys it names), so a
  restored wallet never reads a retired item.
- A new sign-in on the same wallet and network gets a new record id, so a retired id never blocks it.
- An install marker in UserDefaults records that this install has swept the Keychain; a launch without it
  deletes every item of service `org.dash.cardsrelay.session`, because the items then come from an earlier
  install, and sets the marker once that delete succeeded.
- An id leaves the list once its item is gone (deleted, or not found).
- The sweep and the re-delete run inside the store actor, queued with that key's operations; they delete
  only retired items and items of an earlier install, never a live record, so the client's coordinator
  stays the only writer of live sessions.
- While a retired item is still on the device, the store reports «removal pending» for its key: no session
  for any client call, but the merchant details keep Log Out (without the email) so the wallet user can
  sign out again (AC-11).

Clarifications (review 2026-12-11, within this feature; the decision is unchanged):

- When the item's record id cannot be read (the Keychain read fails) or decoded, a failed delete retires the
  account instead: its SHA-256 digest goes to `cardsRelaySession.v1.retiredAccountDigests` (no wallet id in
  the defaults). The store treats a retired account like a retired id; a later successful write to that
  account (a new sign-in) replaces the item and lifts the retirement. The launch sweep deletes retired
  accounts and every item that does not decode, even with no retired id.
- Keys written in this run stay readable while the install marker is unset, so a sign-in made after a
  failed install sweep works in that run. A failed install sweep is tried again by the next store call of the
  run, leaving those keys alone, and sets the marker once every other item is gone; the next launch then keeps
  that sign-in.

Clarifications (re-review 2026-12-11, within this feature; the decision is unchanged):

- `load` does not delete a retired item. The «re-delete» is the next Log Out (`end`) or the launch sweep.
- Any delete of a retired account's item that succeeds (`end`, the install sweep, the retired sweep) lifts the
  account's retirement at once, so a retried Log Out reads «signed out» without a relaunch.

## Consequences

**Positive**
- AC-11 and AC-12 hold across relaunches, restores and reinstalls without any call to CardsRelay.

**Negative**
- Two places to read on `load` (the item and the list).
- If the first-launch sweep fails, the earlier install's items stay in the Keychain until a later launch
  sweeps them: the install marker is set only after a sweep succeeds, and while it is absent `load` answers
  «no record» for every key this run has not written, so those items are never read.

**Neutral**
- The same list can serve a future CardsRelay story that must retire a session.

## Links

- Feature summary: [docs/features/cardsrelay-login/README.md](../features/cardsrelay-login/README.md) — AC-11, AC-12, §6.1
- Related: [ADR-0097](0097-keep-each-session-and-its-email-in-one-device-only-keychain-item.md)
