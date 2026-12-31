# 0139 — Give the pay part three separate calls

- **Status:** Proposed
- **Date:** 2026-12-31
- **Deciders:** romchornyi (ADR author)

## Context

cardsrelay-shielded-pay will pay an order that this part saves and follows. It has its own screens, the PIN and the send. This part must know the order before the payment, the notes the payment will spend, and how the send ended, without the pay part touching storage, history or the card screen.

## Decision drivers

- No Dash leaves for an order that is not saved or not marked as started.
- A result that cannot be saved never reads as a failed payment.
- An order is never paid a second time.
- The PIN stands between saving the order and the send, and a refused PIN must not leave a started order.

## Considered options

1. **Three separate calls** — save, start with the notes, report the result.
2. **Save, and one call that wraps the send** — the pay part passes the send as a closure; starting and reporting happen around it.

## Decision outcome

**Chosen:** option 1. `CardsRelayShieldedOrders` is the only way in:

- **save** takes the payable order the client returned;
- **start** takes the order id and the nullifiers of the planned payment. It refuses when the order is not saved, when it cannot be read, when there are no nullifiers, and when the payment was started before, one that ended as not sent included. The refusals for an order not saved and for no nullifiers say that nothing was sent. The one for an order that cannot be read does not, since an earlier start is then unknown, and the last one says that the payment was already started;
- **report** takes sent, not sent or unclear. A failed write is told apart from every payment result. A report for an order that was never started is a mistake of the caller, but Dash may have left: sent or unclear is saved as the state of the payment and counts as started, so the order is never deleted or paid again; not sent changes nothing. A log line names the missing start.

The pay part calls start after the PIN and right before it hands the payment to the SDK. This is the order of the Core purchase too.

Option 2 makes a forgotten start impossible, but it puts this part around the call that moves money, with the PIN inside it, so that a refused PIN leaves an order that can never be paid.

## Consequences

**Positive**
- The money path stays wholly in the pay part; this part only writes.
- Each call is tested without a send.

**Negative**
- Nothing in the types forces the pay part to call start before the send. An order paid that way has no saved notes, so its history row stays a plain «Sent». Its tests must prove the order of the calls, and that a refused start sends nothing.

**Neutral**
- An app that stops between start and the send leaves a possibly paid order with no row. It is kept, and nothing about it is shown.

## Links

- Summary: [cardsrelay-shielded](../features/cardsrelay-shielded/README.md)
- Related ADRs: [0135](0135-tie-a-shielded-order-to-its-payment-by-the-notes-it-spends.md), [0138](0138-store-the-payment-state-and-write-it-in-one-place.md)
