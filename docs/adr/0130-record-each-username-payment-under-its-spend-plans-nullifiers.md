# 0130 — Record each username payment under its spend plan's nullifiers

- **Status:** Proposed
- **Date:** 2026-12-22
- **Deciders:** Roman Chornyi (owner)

## Context

History names a shielded Sent row from a record the app writes as it hands the payment to the SDK. The record is keyed by the recipient's 43-byte shielded address, so a later payment to the same address replaces it. With non-contacts in scope, two usernames can publish one address, and the later payment would rename the earlier row (AC-12 of the feature forbids that). The send call returns nothing, and the row's id is derived from output commitments that exist only inside the call. The SDK's History row does carry the spent nullifiers, and the Rust spend plan already knows them before the send; the Swift plan does not expose them.

## Decision drivers

- History never names a person the payment did not pay.
- Feature criterion AC-11: a payment is named in every state it has, pending, sent and failed.
- The record must be written before the hand-over, because the SDK saves its History row while it sends.

## Considered options

1. **Expose the plan's nullifiers in the SDK and key the record by them** — a platform change (FFI and Swift); exact binding, known before the send.
2. **Bind in the app by address, amount, account and time** — no platform change; the latest matching record made before a row appeared names it.
3. **Have the send return the history entry id and record after the call** — a platform change; no record when the app is killed or the send fails.

## Decision outcome

**Chosen:** option 1. It is the only one that ties a record to one payment without guessing and also covers pending and failed rows. A record holds the recipient's address, the plan's nullifiers, the recipient's identity, the name it was paid under (a contact's title; the username for anyone else, since a display name is the recipient's own choice) and the hand-over time. A row written as the payment ran is named by the record whose address and nullifier set both equal the row's; where a retry after a failed send spent the same notes, the latest record made before the row was created wins. A row the SDK rebuilt from the chain (`isRebuiltBySync`: no creation time, or dated by a later sync and carrying a note position; it may fold several payments under the first recipient) gets no name, neither from a record nor from a contact publishing its address: it reads «Sent». An address of the wallet's own reads «Sent» before any record is looked at.

## Consequences

**Positive**
- A later payment never renames an earlier row, also when recipients share an address.
- A shielded payment to the same address made from the address field normally matches no record, because it spends other notes.

**Negative**
- After a failed username payment, the same notes can pay the same address from the address field; that row takes the failed payment's recipient. Accepted: wrong only where two people publish the address.
- After a local store reset, a restore or on another device, rebuilt rows read «Sent», although a record or a contact would fit.
- A platform pull request is a dependency of this feature: the app cannot meet AC-11 and AC-12 without it.
- The address-keyed record of shielded contact payments is replaced, together with its «record first by address» rule.

**Neutral**
- The nullifiers are public on chain once the payment executes; the app keeps them in its preferences with the other record fields, so they are in device backups.
- The records grow by one per username payment.

## Links

- Feature summary: [Pay any username](../features/shielded-username-payments/README.md)
- Related ADR: [0132](0132-give-username-payments-a-payer-scope-whose-identity-is-optional.md)

## Amendment 2026-12-28

A rebuilt row can have a creation time: a later sync dates it and gives it a note position. «Rebuilt from the chain» in this record means a row `PersistentShieldedActivity.isRebuiltBySync` marks (`createdAtMs == 0 || hasMinNotePosition`), and «written as the payment ran» means every other row. The decision is unchanged.

## Amendment 2026-12-29

A rebuilt row gets no name (feature owner): a sync folds everything sent at one batch height into
one row with the first recipient's address and only some nullifiers, so naming it can put two payments under one
person. This replaces the earlier rule, which named a rebuilt row where every record holding its nullifiers agreed.

## Amendment 2026-12-30

Records are stored and read per wallet and network, whichever identity paid: a read by the active identity named no record before the identity was known after a start, and let one identity's failed payment name another's row. Records that do not decode leave every row unnamed; once a list was set aside as unreadable, no row of that wallet and network is named from a contact. The decision is unchanged.
