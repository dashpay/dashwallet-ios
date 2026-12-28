# 0113 — Run a CardsRelay purchase in its own object

- **Status:** Proposed
- **Date:** 2026-12-21
- **Deciders:** romchornyi (ADR author)

## Context

`DashSpendPayViewModel.purchaseGiftCardAndPay` runs the CTX and PiggyCards purchases inline and refuses CardsRelay. A
CardsRelay purchase has more steps than either: an attempt that can be repeated under the same key, a wait between
orders, a check of the answer, an order saved before the payment, and a last check after the PIN. The view model had
about 1700 lines before this change and also holds the amount, savings, wallet checks and sheets of all three providers.

## Decision drivers

- at most 1 payment per order in 100% of cases, tested over every outcome of the order and the payment.
- 0 changed outcomes for CTX and PiggyCards.
- AGENTS.md guardrail 4: one file, one responsibility.

## Considered options

1. **A `CardsRelayPurchase` object** next to the CardsRelay client owns the attempt and the steps; the view model gives
   it the confirmed snapshot, shows the sheets it asks for and presents its result.
2. **A branch in the view model** — write the steps into the `.cardsRelay` case, as CTX and PiggyCards do.

## Decision outcome

**Chosen:** option 1. The money rules get one owner that a test can drive with a scripted client, send service and store,
without a screen. The view model keeps what is on the screen: the sheets, the price question through the existing
`confirmQuote`, and the dialogs. One `CardsRelayPurchase` lives as long as its purchase screen, which gives the attempt
exactly the life AC-09 asks for. The wallet and network are captured once at the start and compared at every later step.

## Consequences

**Positive**
- Every step and interruption can be tested alone; the CTX and PiggyCards branches are not edited.
- MO-1191 finds the order rules in one place.

**Negative**
- One more type, and a boundary to keep: the purchase never shows a sheet itself, the view model never decides a step.
- The three providers no longer share one shape of purchase code.

**Neutral**
- CTX and PiggyCards could move to objects of their own later; nothing here needs it.

## Links

- Feature summary: [docs/features/cardsrelay-purchase/README.md](../features/cardsrelay-purchase/README.md) — AC-07 to AC-10
- Related: [0114](0114-save-cardsrelay-orders-in-their-own-table.md),
  [0115](0115-write-the-payments-txid-to-the-order-before-broadcasting.md)
