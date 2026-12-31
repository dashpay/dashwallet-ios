# 0138 — Store the payment state and write it in one place

- **Status:** Proposed
- **Date:** 2026-12-31
- **Deciders:** romchornyi (ADR author)

## Context

Whether a shielded order is paid follows from three sources that come at different times and in any order: the row of its payment, the result of the wallet's own send, and CardsRelay's word. The app can stop between any two of them, and a failed row can still be corrected to confirmed. The answer decides whether the wallet user reads that the card is coming, that the payment is being checked, or that it did not go through.

## Decision drivers

- No state may invite a second payment.
- Paid is final and keeps its first proof; every other state follows a row that is corrected later.
- Each change and the source that made it are in the log.

## Considered options

1. **Store every state** — the order holds its current payment state and the source that set it.
2. **Store only the first proof of paid** — and work out the rest at each read.

## Decision outcome

**Chosen:** option 1. The state is one of: possibly paid, payment not sent, paid. An order that was never started has none; a result reported for it without a start is kept all the same: sent makes it paid, unclear makes it possibly paid, not sent changes nothing. The three sources do not write the field themselves. They call one function of the store that, in one transaction, reads the order, applies the rules as a pure function, and writes the state and its source only when they changed:

- paid never changes again, and `paidAt` is set with it, once;
- the result of the send is stored too, because «not sent» depends on it when there is no row;
- CardsRelay's word is applied in the same transaction that stores its answer. An answer that says nothing about the payment changes nothing.

A stored state can fall behind its row when the app stops between the two. So the state is checked against the row again when the app starts, when the wallet or network changes, when shielded rows change, and before a card screen first shows it.

## Consequences

**Positive**
- The screen, the check at the app start and the log read one field, and a log line is written exactly when the state changes.
- The rules are one pure function, tested over every combination of row, send result, answer and earlier state.

**Negative**
- The stored state can be behind until the next check against the row. A new place that shows the state must check first.

**Neutral**
- Existing Core orders have no payment state; their rules do not change.

## Links

- Summary: [cardsrelay-shielded](../features/cardsrelay-shielded/README.md)
- Related ADRs: [0135](0135-tie-a-shielded-order-to-its-payment-by-the-notes-it-spends.md)
