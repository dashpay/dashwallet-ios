# 0136 — Keep shielded answers in the same table under the order id

- **Status:** Proposed
- **Date:** 2026-12-31
- **Deciders:** romchornyi (ADR author)

## Context

`cardsrelay_order_reads` holds what CardsRelay answered: the state, the received card and the refund. Its primary key is the transaction id of the payment, which a shielded payment does not have. The table holds card secrets, and its migration is already on devices of testers and developers. The payment network, the Dash amount, the notes, the start and the state of the payment also need a place.

## Decision drivers

- The update changes no saved purchase.
- One incoming payment is the refund of at most one order, Core or shielded.
- A wipe removes everything in one transaction.
- `AGENTS.md` guardrails 1 and 3: no copies of code, no invented values.

## Considered options

1. **One table, two kinds of keys** — rebuild `cardsrelay_order_reads` so that the transaction id may be missing.
2. **A second table for shielded orders** — the same columns, keyed by the order id.
3. **A made-up key in place of the transaction id** — a hash of the order id, also 32 bytes.

## Decision outcome

**Chosen:** option 1. One new migration, in the one transaction the migration manager opens for it:

- creates the new `cardsrelay_order_reads` with an optional, unique `txId`, copies every row as it is, and replaces the old table. A partial unique index on `orderId` covers the rows without a `txId`. `refundLabelTxId` stays unique over both kinds;
- adds to `cardsrelay_orders` the payment network (`core` for every existing row) and optional columns for the Dash amount, the start, the notes, the result of the send, and the payment state with its source.

`paidAt` of a shielded order is the payment time: the moment the wallet first decided that the order is paid. The code that links, repairs or removes Core orders reads the payment network from each row, so it also works on the old tables when the migration failed. Option 2 would keep two copies of reading, writing, wiping and refund naming, and only code would keep one refund from naming two orders. Option 3 puts a value into a transaction id column that is not one.

## Consequences

**Positive**
- The database itself refuses a second order for one refund.
- A wipe, a stored card and a refund use the code Core uses.

**Negative**
- Rows with card secrets are copied. A failure rolls back to the old table; a test compares every row of a database of the previous version.
- An older build started on the new database does not know shielded orders: it would remove a started one after 24 hours and cannot read an answer without a `txId`. This concerns only testers who install an older build.

**Neutral**
- [ADR-0117](0117-keep-what-cardsrelay-answered-in-its-own-table-keyed-by-the-payment-txid.md) is amended: the transaction id is the key of a Core answer only.

## Links

- Summary: [cardsrelay-shielded](../features/cardsrelay-shielded/README.md)
- Related ADRs: [0137](0137-name-a-purchase-by-a-transaction-or-a-shielded-order.md); [ADR-0117](0117-keep-what-cardsrelay-answered-in-its-own-table-keyed-by-the-payment-txid.md)
