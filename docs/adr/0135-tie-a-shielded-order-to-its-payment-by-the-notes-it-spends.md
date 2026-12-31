# 0135 — Tie a shielded order to its payment by the notes it spends

- **Status:** Proposed
- **Date:** 2026-12-31
- **Deciders:** romchornyi (ADR author)

## Context

A shielded payment has no transaction id, and `shieldedTransfer` returns nothing about the history row it creates. The wallet must still know which row pays which order and whether that payment went through. CardsRelay does not promise a payment address of its own for every order. DashPay Desktop ties an order to the exact payment through a hook the SDK calls before sending; iOS cannot reach that hook. Since platform#8110 a planned payment names the nullifiers of the notes it will spend, and the SDK stores the same set in the history row.

## Decision drivers

- A foreign or repeated payment must not make an order look paid.
- The row must lead to the card, also after a restart.
- What cannot be tied to its payment must not be paid.
- The username payments of MO-1238 already use this rule (ADR-0130 on its branch).

## Considered options

1. **The notes of the planned payment, with the address** — saved in the order before the payment is handed to the SDK.
2. **The payment address alone** — any payment to the address of a saved order is its payment; a second order with a known address is refused.
3. **The SDK's hook before sending, as DashPay Desktop** — the exact history entry id, saved before the payment leaves.

## Decision outcome

**Chosen:** option 1. When a payment is marked as started, the order keeps the nullifiers of its plan, at least one, and the time of the start, in one write that must succeed before the payment is handed to the SDK. A history row belongs to an order when its recipient is the order's payment address, its set of nullifiers equals the saved set, and the start is not later than the row. If several orders fit, the latest start wins. A row the SDK rebuilt during a sync (no creation time, or a note position) belongs to no order: it can fold several payments together.

Option 2 rests on a promise CardsRelay does not make. Option 3 needs a new FFI and Swift interface and a move over 400 platform commits, and the hook would stand before every shielded payment of the wallet. It is kept as a follow-up: platform#8227.

## Consequences

**Positive**
- Two orders with one payment address keep their own rows, and a payment by hand to that address stays a plain «Sent».
- No platform work and no SDK version change in this part.

**Negative**
- After a failed payment its notes are free again. A later payment that spends exactly the same notes to the same address would be taken for the order's payment.
- After a reset of the wallet's local data the rebuilt row reads «Sent» (accepted: nothing is recovered after a reinstall, as for Core).
- The pay part needs an SDK version with platform#8110.

**Neutral**
- The nullifiers are public on the chain once the payment executes, but on the device they link an order to a payment, so they are never logged.
- Moving to the hook later means one more saved field, not a new table.
- The rule is written as a shared function that knows neither cards nor usernames. MO-1238 has the same rule on an unmerged branch; whichever part is merged second removes the copy.

## Links

- Summary: [cardsrelay-shielded](../features/cardsrelay-shielded/README.md)
- Related ADRs: [0138](0138-store-the-payment-state-and-write-it-in-one-place.md), [0139](0139-give-the-pay-part-three-separate-calls.md); platform#6265, platform#8110, platform#8227
