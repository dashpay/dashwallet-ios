# 0128 — Keep the identity's private balance apart from Shielded and move it only when the user says so

- **Status:** Proposed
- **Date:** 2026-12-29
- **Deciders:** llbartekll (ADR author)

## Context

From protocol 16 a contact request that goes through a key exchange carries a Shielded address, so two people can pay
each other with nothing on chain that links them. That address does not belong to the wallet's Shielded balance: the SDK
gives the identity a Shielded account of its own, and a payment from a contact arrives there.

Until now the wallet did not read that account's balance. A payment that arrived in it was a row in the Home history,
and its amount was in no figure the wallet shows.

The SDK reads the balance of the account only after the wallet has proved, with its recovery phrase, that the account
belongs to the identity. The proof costs nothing on the network and is kept for one process. A spend takes its notes
from one account, so the two balances cannot be spent together.

## Decision drivers

- Money a contact sent is visible, and counted, without the user having to look for it.
- A figure is never one the wallet cannot spend from where it is shown.
- Nothing leaves a balance without the PIN on a confirmation that showed the fee
  ([ADR-0093](0093-ask-for-the-pin-on-the-confirmations-send-for-the-whole-debit.md)).
- A balance the wallet does not know is not shown as zero.

## Considered options

1. **A balance of its own in More, counted in the Home total, moved by the user.** The rows of the Home breakdown then do
   not add up to the total, because this part has no row there.
2. **Add it to the Shielded balance.** One figure less, but Send would offer an amount no single spend can carry.
3. **Move each payment to Shielded as it arrives.** One balance, but every payment then costs a fee nobody agreed to, and
   a payment smaller than its fee cannot be moved at all.
4. **A row of its own on Home.** The sum adds up, but the row is there for everyone who has an identity, and most of them
   have never been paid this way.

## Decision outcome

**Chosen:** option 1, by the product owner's decision of 2026-12-29.

- The balance is a card in More, "Identity Shielded", for a wallet that has an identity. Only the active identity is
  handled.
- Home's total counts it. While the wallet cannot tell the balance, the total is labelled "Known balance", as for every
  other balance it cannot read. The amount held by a payment that has not settled is a note on the card and in no total.
- It is never added to the Shielded balance, to a source Send offers, or to a Max.
- The figure comes from the SDK's balance of the account alone. The list of received payments says which contact's
  address was paid; it is never summed into a balance.
- The wallet proves the account by itself, at each start and after an identity is registered, found or switched. This
  reads the recovery phrase from the Keychain once each time. When the Keychain is locked the balance is not known, and
  the wallet tries again when the app becomes active and after each sync.
- Only the user moves the balance to Shielded, after seeing the amount and the fee.
- When the fee would take all of it, the card says so and names the least a move costs. It does not call the balance
  smaller than that fee: a balance made of many small payments costs more to move.

## Consequences

- The recovery phrase is read at every start of a wallet that has an identity.
- The breakdown on Home can add up to less than the total.
- Both the balance and the list of payments live in memory: a new start shows "Syncing…" until the first read.
- A wallet with more than one identity shows the balance of the active one only.

## Links

- [ADR-0093](0093-ask-for-the-pin-on-the-confirmations-send-for-the-whole-debit.md)
- [ADR-0126](0126-send-contact-requests-by-the-sdks-route-and-pay-private-ones-from-shielded.md)
