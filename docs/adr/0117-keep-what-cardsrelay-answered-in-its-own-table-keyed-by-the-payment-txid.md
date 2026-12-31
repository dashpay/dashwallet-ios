# 0117 — Keep what CardsRelay answered in its own table keyed by the payment's txid

- **Status:** Proposed
- **Date:** 2026-12-21
- **Deciders:** romchornyi (ADR author)

## Context

The card screen must show a received card offline and after a restart (AC-05), keep the last order state (AC-07) and know which payment is the refund (AC-13, AC-14). This is a schema migration on users' devices. Bought cards are in `gift_cards`, saved orders in `cardsrelay_orders`; a purchase can be known as CardsRelay's with no saved order (AC-19).

## Decision drivers

- AC-05: a received card stays readable without CardsRelay, also with no saved order (AC-19).
- AC-04: a number and a redeem link can be present on one card.
- AC-21: 0 changed outcomes for CTX and PiggyCards.
- Spec §6.1: card secrets are deleted with their wallet.
- Orders of several cards and partial refunds exist in CardsRelay's API and are out of scope now.

## Considered options

1. **A table of its own**, `cardsrelay_order_reads`, keyed by the payment's txid, with the cards as one JSON column.
2. **State and refund columns, and the cards, on `cardsrelay_orders`**, keyed by the order id.
3. **The card in `gift_cards`** as for CTX, with state and refund columns on `cardsrelay_orders`.

## Decision outcome

**Chosen:** option 1. One new migration creates `cardsrelay_order_reads`: `txId` (primary key, the same value as `gift_cards.txId`), `orderId` (from the answer that writes the row), `walletId` and `network` of the read, `status` and `reason` as the strings CardsRelay sent, `stateReadAt`, `cards` (a JSON list the app encodes, without `barcodeUrl`), `cardsReceivedAt`, `refundTxId`, `refundAmount`, `refundSentAt`, `refundLabelTxId` (unique) and `refundLabelBasis` (`txid` or `fit`). A label by `txid` clears, in the same write, another row's label by `fit` on that transaction. Writes go through `CardsRelayOrderStore`, which throws on failure. Stored cards are never replaced by an empty answer, and checking stops only after they were written. `gift_cards` and `cardsrelay_orders` keep their columns; the same migration adds the missing `txId` index to `cardsrelay_orders`. Option 2 has no row for AC-19 and mixes CardsRelay's answer into the wallet's own payment record; option 3 has one `number` field for both a number and a link, swallows write errors and has no wallet to wipe by.

## Consequences

**Positive**
- An order of several cards needs no migration: the list already holds them.
- The shared `gift_cards` table and its DAO are untouched, independent of the open #1542 and #1544.
- A state CardsRelay adds later is kept as sent and read correctly by a later app version.

**Negative**
- A CardsRelay purchase now lives in three tables, and the card screen and the history read a second source.
- Deleting a wallet must delete these rows too, by txid and by wallet, including rows with no saved order, and a failed deletion must be repeated as for orders.

**Neutral**
- The card secrets are stored in the app database as CTX and PiggyCards cards are.
- The new table is a new migration; the orders migration, already on development devices, is not edited.

## Links

- Spec: [spec.md](../spec.md)
- SAD: [sad.md](../sad.md) §4
- Related: [ADR-0120](0120-encode-itf-code-39-ean-13-and-upc-a-in-the-app.md); ADR-0114 and ADR-0115 of the repository's log

## Amendment 2026-12-31 — answers without a transaction id

An order paid from the shielded balance has no transaction id, so the transaction id is the key of a Core answer only. `txId` is unique but may be missing; a row without it belongs to a shielded order and is unique by `orderId`. `refundLabelTxId` stays unique over both kinds, so one incoming payment is the refund of at most one order. Decision: [ADR-0136](0136-keep-shielded-answers-in-the-same-table-under-the-order-id.md).
