# 0125 — Publish the shielded address from a session-owned publisher through the profile store

- **Status:** Proposed
- **Date:** 2026-12-28
- **Deciders:** Roman Chornyi (owner), with Claude during the design and review passes. Becomes Accepted only on a non-author Reviewer's approval of the PR that carries it (ADR-0001 rule 3).

## Context

MO-1236 drops My Profile's Publish, Remove and Replace controls: the app adds the active
identity's default shielded address to its DashPay profile by itself, on testnet and mainnet, and
My Profile only shows a status line (Published, Not published yet — «Not published» once the
app will not add it by itself — Updating…). The write is a signed profile document on Platform:
it costs credits, it can be refused (no credits, a duplicate create), and its outcome can be
unknown (sent, not confirmed). The holder can save the profile from
Edit Profile at the same time, and a wallet can be wiped and the same seed imported again while a
read or a write is still running. The proved profile read is ADR-0117's; the session's Identity
Shielded scope is ADR-0104's.

## Decision drivers

- No unasked spending: at most one automatic signed write per identity and network for a run of
  the app (AC-07, AC-11), one more after each rise of the identity's credits that follows a
  refusal for credits, at most three of those per identity, network and wallet in a run, and
  never a second write after one whose outcome is not known.
- One write path: the automatic write goes through one store entry, under the profile
  coordinator's write slot that Edit Profile's save takes too (fix-review-findings «prefer one
  choke point»).
- What the device remembers is true after a wipe and re-import of the same seed: no state of the
  deleted wallet comes back, and no late result of it changes the new one.
- The holder's own Edit Profile save never loses input and never carries a field it did not edit.
- A message of the app never covers or dismisses another flow's screen, alert or PIN prompt.

## Considered options

1. **A session-owned publisher writing through the profile store** — `ProfileShieldedAddressAutoPublisher`
   is created and ticked by `PlatformAddressSyncCoordinator` (as the session's other identity
   state), decides with one pure table (`ProfileShieldedAutoPublishDecision`) and writes through
   `ProfileShieldedAddressStore.executeAutomatic`, the store's no-PIN entry under the profile
   coordinator's write slot. Device facts live in one `UserDefaults` record scoped by network,
   wallet and identity.
2. **Publish from My Profile when it opens** — the old screen's view model writes when the holder
   opens the profile. Nothing is published for a holder who never opens it, and the write would
   depend on a screen's lifetime.
3. **Carry the address in every Edit Profile save** — the first save writes the address with the
   holder's fields. Edit Profile would sign a field the holder did not edit, and a wallet that
   never saves would never publish.
4. **Keep the device facts in SwiftData next to the identity** — a schema change and a migration
   for three flags per identity, and the wipe already clears per-wallet `UserDefaults` stores.

## Decision outcome

**Chosen:** option 1. The publisher belongs to the session, not to a screen; it writes only
through the profile store; its facts live in a scoped `UserDefaults` record that every wipe clears
and that every write after an `await` checks against a wipe ticket.

- **Owner.** `PlatformAddressSyncCoordinator` owns one publisher for the run of the app and ticks
  it on the scope, Identity Shielded's and the store's state, the foreground, the registration
  status and the end of a pending Edit Profile save. An open My Profile does not hold the write:
  the section has no control that writes, and shows «Updating the profile…» while the write runs.
  The section follows the record without predicting it: the reader records each proved reading
  in one step (mark, end of the credits message, state) and returns the record's ticket of the
  scope the result is current for, the one after its own write when nothing moved the ticket
  during the read. The ticket moves on a clear, an ended profile write and a change of the
  scope's state or mark (not on the credits message or another scope). The section reads again
  once the scope's current ticket differs from the shown result's, or, after a wait for a write,
  from the wait's start: at the wait's limit it then reads instead of showing «Not known». Its
  own read's record write never does. The publisher runs on testnet and
  mainnet only, named one by one in `runsOn`, so a new network stays off until someone decides it.
- **The record.** `ProfileShieldedAddressPublishRecord` keeps three keys per scope,
  `<base>.v1.<network>.<walletIdHex>.<identityIdHex>`, with the bases
  `profileShieldedAddressPublishMark` (set only, removed only by a wipe), `profileShieldedAddressLastKnownState`
  (`published` / `notPublished`, replaced by each proved reading) and
  `profileShieldedAddressCreditsMessage`. No address, credits figure or Platform text is stored.
  `SwiftDashSDKWalletWiper` clears a wallet's keys on every network when the wallet is deleted
  (not while the wallet is kept on another scope) and every key on the full wipe.
- **One write per run, and the retries.** An identity and network get one attempt per run of the
  app; it is given back only when nothing was signed, or by a rise of the credits after a credits
  refusal (below). A fresh read failed, a write not delivered,
  or one stopped for the host's wallet, network or identity is tried again after 60 s, as is an
  attempt whose credits read before the write had no answer. The wait of a host stop and of that
  credits read lasts only while the store keeps the scope it started in (a scope epoch); the others are
  facts of the identity on the network and stand across a switch away and back; a network whose profiles cannot hold the field after an hour; a write
  whose outcome is not known is never written again, only read back, every 60 s five times and
  hourly after that, until it shows the address. One timer per identity and network. A
  duplicate-create refusal counts as the run's write; the address waits for the next launch.
  A mark (the profile was proved to name the own address, another one, or a value that is not an
  address) ends the automatic publish for that scope for good.
- **A rise of the credits after a credits refusal.** After a write Platform refused for credits,
  any rise of that identity's credits the publisher's own read answers, in the refusal's wallet, allows one more
  write in the run (MO-1236's credits criterion, Roman 2026-12-28). Whatever added the credits
  counts — the Top Up the credits banner opens, a Send, a top-up that ended «sent, not confirmed»
  and landed later, a resumed lock — and the rule lives in one place, the publisher, over only
  what its own reads of the credits return within their 30 s (never a cache or another screen's
  read: a rise another screen saw counts at the publisher's next own read), while the store's
  scope is still the read's and no newer read decided the refusal. Every write, the first and each retry, is preceded by a read of
  the identity's credits from Platform (Roman 2026-12-28): with no answer within 30 s there is no
  write this time, the attempt (or the grant) is given back and the decision is taken again after
  60 s, or at once when the store's scope changes. That answer is the baseline of a refusal, lowered to any lower credits read since, so a
  balance the app saw earlier never hides a top-up; a rise above it grants, so a top-up during the
  write counts. The
  refusal waits from its outcome on, and the credits are read right then. Each tick only ends a
  refusal that no longer waits and keeps its reads scheduled; the publisher reads the credits
  itself right after the refusal, on a completed top-up and on the return to the foreground, and every 60 s five times,
  then every five minutes (a top-up or the foreground starts the short reads again), while the
  refusal waits and its scope is the session's; each read waits at most 30 s. A refusal ends
  without a grant once the record or its wallet was cleared since its ticket, the scope is marked,
  or the run's retries are spent. The grant is checked against that ticket again when the write
  is decided; only a signed write uses it up. At most one write per rise, and at most three
  retries per identity, network and wallet in a run of the app (Roman 2026-12-28: anyone can send
  credits to an identity): after the third retry is refused for credits nothing waits for a rise,
  the credits message stays, and the next run tries again. Never after a write whose outcome is
  not known or a refusal for another reason.
- **The reading fence.** A read or write takes a ticket from the record before its first `await`.
  Every record write after an `await` (the mark, the last known state, the credits message set and
  cleared) is a no-op once the record or the scope's wallet was cleared since the ticket. A reading
  that a profile write of this device crossed (written, or not confirmed) records no last known
  state; the read back after the write does. Otherwise the last reading to end wins: a reading has
  no Platform height to order by.
- **Edit Profile.** Its Save waits up to 30 s for an automatic write in flight and is refused
  after that with the editor's input kept; a save of the holder's that passed the gate holds off
  the automatic write until it ends. An attempt counts as in flight from the store's fresh profile
  read on, not during the credits read before it: a save that passes its gate while the credits
  are read goes on at once, and the attempt, which checks for another write again when that read
  answers, is given back with nothing signed and decided again when the save ends. A save never carries the shielded address: the first save
  writes only the holder's fields, and the automatic write adds the address after it.
- **The credits message.** A refusal for credits sets the scope's credits message in the record.
  It is an inline banner in the content of Home and My Profile, not a modal: it presents nothing
  by itself, stays until the holder closes it or it no longer applies (the address read as
  published or another address read, a later automatic write that ends any other signed way than
  a new credits refusal, another identity, wallet or network becomes the session's, a wipe) and
  survives a restart. Closing it does not cancel a retry a later top-up brings. It is not announced to VoiceOver when it appears by itself. Its
  Top Up opens the identity's existing Top Up: in place on My Profile, and from Home by opening
  My Profile with it.

## Consequences

**Positive**
- Every automatic write passes the store's write slot and outcome classification; Edit Profile and
  the publisher cannot sign two writes at once.
- The table is pure and tested row by row; the publisher's lifecycle is tested with fakes.
- A wipe and re-import of the same seed starts with no mark, state or message of the deleted
  wallet, and no late reading of it changes the new one.

**Negative**
- The record is per device: another device of the same wallet reads the profile again and keeps
  its own mark and message.
- The fence orders readings by when they end, not by Platform's order; two readings without a
  write of this device between them can leave an older state until the next reading.
- The ticket counters live in memory for the run of the app; they guard against a wipe in the same
  run, which is the only time a late result can exist.

## Links

- [ADR-0104](0104-hold-identity-shielded-state-in-one-session-scoped-store.md) (session-scoped Identity Shielded store),
  [ADR-0117](0117-read-the-own-profile-with-a-proved-document-query-that-reports-failure.md) (proved own-profile read).
- MO-1236 acceptance criteria AC-01, AC-02, AC-07, AC-11.
