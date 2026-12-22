# 0119 — Derive the refund label from the stored read through its own history provider

- **Status:** Proposed
- **Date:** 2026-12-21
- **Deciders:** romchornyi (ADR author)

## Context

A refund arrives as an incoming transaction with its own txid. History titles come from metadata providers keyed by txid, and a row that `GiftCardMetadataProvider` describes opens the card screen, which a refund payment has none of.

## Decision drivers

- AC-13: the label follows CardsRelay's transaction id, also when the payment arrives later.
- AC-14: at most one payment per refund, a given name stays, a txid moves it.
- Invariant: no payment is named a refund while CardsRelay has not said the order is refunded.

## Considered options

1. **A separate provider** that reads the label and the refund txid from `cardsrelay_order_reads` and publishes a title; nothing is written into the transaction's metadata.
2. **Write the title into the transaction's metadata** (`tx_userinfo`).
3. **Extend `GiftCardMetadataProvider`** to title refunds too.

## Decision outcome

**Chosen:** option 1. A `CardsRelayRefundMetadataProvider` publishes a title naming the merchant's gift card refund for the labelled transaction, only when that transaction is incoming; it loads at launch and looks again when the wallet stores new transactions while a named transaction id is still unseen. The fit rule of AC-14 is a pure function (what arrived at the refund address is the paid amount less at most a network fee) run when a refunded answer carries no transaction id and no name is given yet; it never picks a transaction CardsRelay gave for another order, and a transaction id wins over a name given by fit. A refund row opens the normal transaction details.

## Consequences

**Positive**
- Moving a label is one update of one column; nothing stale is left elsewhere.
- A refund row never opens a card screen that does not exist.
- The wallet user's own category and note on the transaction are not touched.

**Negative**
- The history has one more provider to merge.
- The label lives only in this device's database and is lost with a reinstall (spec §1, accepted).

**Neutral**
- Exports and other readers of `tx_userinfo` do not see the label.

## Links

- Spec: [spec.md](../spec.md)
- SAD: [sad.md](../sad.md) §4
- Related: [ADR-0117](0117-keep-what-cardsrelay-answered-in-its-own-table-keyed-by-the-payment-txid.md)
