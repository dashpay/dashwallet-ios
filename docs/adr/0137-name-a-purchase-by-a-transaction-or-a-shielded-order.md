# 0137 — Name a purchase by a transaction or a shielded order

- **Status:** Proposed
- **Date:** 2026-12-31
- **Deciders:** romchornyi (ADR author)

## Context

From the tap in the history to the object that asks CardsRelay, a purchase is named by the 32-byte transaction id of its payment. CTX and PiggyCards use the same card screen. A shielded order has only its order id. A shielded order must get the same texts and pace as a Core one.

## Decision drivers

- The screen, sign-in and foreign account behave as for Core.
- The screen never shows an empty or invented transaction id.
- CTX, PiggyCards and Core behave as before.

## Considered options

1. **One purchase key for the existing screen** — an enum: a Core transaction or a shielded order.
2. **A screen model and checks of their own for shielded orders** — only the look is shared.

## Decision outcome

**Chosen:** option 1. `GiftCardPurchaseKey` has the cases `transaction` (transaction id) and `shieldedOrder` (order id). The sheet, its view model, the card screen object, the checks and the store take it in place of the bare transaction id. Each place decides per case, without a wildcard: what needs a Core transaction (its details, the refund by amount, the support line, the lookup by transaction) exists only in the first case. A shielded purchase has no `gift_cards` row; its merchant, price and savings come from the saved order. For a paid order the texts are Core's. The two states Core does not have, possibly paid and payment not sent, get their texts from a type of their own, so `CardsRelayOrderState` keeps describing only CardsRelay's word about a paid order.

Option 2 leaves the Core code alone, but it doubles the texts, the pace, the sign-in and the foreign account rules, which must stay the same.

## Consequences

**Positive**
- The compiler shows every place that took a transaction id for granted.
- One screen, one set of texts and one set of rules.

**Negative**
- Signatures used by CTX and PiggyCards change, though not their behaviour. Their existing tests must pass with no other change.

**Neutral**
- History providers stay keyed by transaction id; a shielded row gets its purchase when the row is built.

## Links

- Summary: [cardsrelay-shielded](../features/cardsrelay-shielded/README.md)
- Related ADRs: [0136](0136-keep-shielded-answers-in-the-same-table-under-the-order-id.md); [ADR-0118](0118-check-the-order-in-its-own-object-that-writes-to-the-store-the-screen-reads.md)
