# 0098 — Retire unremovable CardsRelay sessions in a list outside the Keychain

- **Status:** Proposed
- **Date:** 2026-12-10
- **Deciders:** romchornyi (ADR author)

## Context

A session the wallet user signed out of, or of a removed or wiped wallet, must never be used again, also
after a relaunch and after the same wallet is restored, and the wallet retries its removal at each launch
(spec AC-11, AC-12, clarify 2026-12-10). The MO-1198 client keeps «never used again» in memory for the current
app run. After a failed end it also asks the store to mark the record (`markRenewalStarted`), so that a relaunch
ends it, but a store that cannot write that mark still needs its own record of the retirement.
A Keychain delete fails mostly when the Keychain cannot be used (for example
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
state or its own renewal mark. Against this store that mark is a no-op on a retired record (it reads as
missing), because the retired list already covers it.

Rules:

- The list survives a wallet removal and a full wipe (the wiper clears only the keys it names), so a
  restored wallet never reads a retired item.
- A new sign-in on the same wallet and network gets a new record id, so a retired id never blocks it.
- Each item carries the id of the install that wrote it; every write sets it. The id is kept in UserDefaults, so
  a reinstall gets a new one; it is made only by the first item write the Keychain takes, never by a read or a
  sweep, so a launch before the first unlock after a reboot (UserDefaults cannot be read then) makes none and
  deletes nothing (PR review 2026-12-18), and only an item of the current install is ever read as a session. An item written
  before the field existed is this install's once the install sweep has finished (that sweep left no other
  item), and is deleted before it. Every launch sweep also deletes an item of another install that is still
  there (for example one whose install id never reached the disk). An install marker in
  UserDefaults records that this install has swept the Keychain; until it is set, the store deletes every item
  of service `org.dash.cardsrelay.session` of another install (or that does not decode) and sets the marker
  once that delete succeeded.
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
- A failed install sweep is tried again by the next store call, on this launch or a later one, and sets the
  marker once every other install's item is gone. It never deletes an item of the current install, so a
  sign-in made after a failed install sweep survives the relaunch too (PR review 2026-12-18: the earlier rule
  kept such a sign-in in memory for one run only, and the next launch deleted it).

Clarifications (re-review 2026-12-11, within this feature; the decision is unchanged):

- The launch sweep waits for protected data: launched while the device is locked (in the background, before the
  first unlock after a reboot included), the app runs it at the first `protectedDataDidBecomeAvailableNotification`
  or activation that finds protected data available, not before (PR review 2026-12-18). A
  process the system started before the first unlock that still reads UserDefaults as empty after the unlock could
  take this install's items for another install's and delete them; accepted (Roman, 2026-12-18), it fails toward
  signing out.
- `load` does not delete a retired item. The «re-delete» is the next Log Out (`end`) or the launch sweep.
- Any delete of a retired account's item that succeeds (`end`, the install sweep, the retired sweep) lifts the
  account's retirement at once, so a retried Log Out reads «signed out» without a relaunch.

## Consequences

**Positive**
- AC-11 and AC-12 hold across relaunches, restores and reinstalls without any call to CardsRelay.

**Negative**
- Two places to read on `load` (the item and the list).
- If a delete of the first-launch sweep fails, the earlier install's item stays in the Keychain until a later
  sweep removes it: the install marker is set only after every delete succeeded, and an item of another install
  is never read.
- A retirement is durable against the app process ending at any point: UserDefaults hands the write to the
  system's preferences process at once. It is not durable against a power loss or an OS crash before the system
  writes it to disk (PR review 2026-12-18).
- Two rare cases end a session of this install on the device, never read another install's one (accepted,
  Roman, 2026-12-18): a power loss or an OS crash after a new install id was made and stamped into an item, before
  the system writes UserDefaults to disk (the next launch takes the item for another install's and deletes it);
  and an upgrade from a pre-release build of this feature whose install sweep never finished (its items carry no
  install id). The wallet user signs in again.

**Neutral**
- The same list can serve a future CardsRelay story that must retire a session.

## Links

- Feature summary: [docs/features/cardsrelay-login/README.md](../features/cardsrelay-login/README.md) — AC-11, AC-12, §6.1
- Related: [ADR-0097](0097-keep-each-session-and-its-email-in-one-device-only-keychain-item.md)
