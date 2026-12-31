# CardsRelay purchase: Confirm orders the card and pays it once

**Owner:** romchornyi · Introduced in the stacked PRs of MO-1189 · Decisions: [ADR-0113](../../adr/0113-run-a-cardsrelay-purchase-in-its-own-object.md) a purchase runs in its own object; [ADR-0114](../../adr/0114-save-cardsrelay-orders-in-their-own-table.md) orders have their own table; [ADR-0115](../../adr/0115-write-the-payments-txid-to-the-order-before-broadcasting.md) the payment's txid is saved before the broadcast; [ADR-0116](../../adr/0116-report-a-definite-refusal-after-still-processing-as-itself.md) a definite refusal is reported as itself

## Why

A wallet user could choose a CardsRelay card and its amount ([cardsrelay-amount](../cardsrelay-amount/README.md)), but
Confirm refused. Now Confirm buys the card. The sharpest risk it closes: a payment whose outcome is unknown looks like an
unpaid order, so paying again would send Dash twice.

## What changed

- **Confirm** places one CardsRelay order for the chosen card, compares its quote with the confirmed Dash amount, saves the
  order, asks for the PIN and pays the exact quote, with the network fee on top. The gift card details then open.
- **Price:** a quote more than 0.5% above the confirmed Dash amount asks first, on the existing Price updated sheet.
- **Checks before paying:** the order must be unpaid, in Dash, for an address of the active network, with one positive
  amount and the refund address the wallet sent. An answer that names another payment network than Core is not paid. The expiry, wallet and network are checked again after the PIN, right before
  the payment is handed to the network.
- **Refund address:** the wallet's next unused regular address, sent with the order, with no question.
- **Trying again:** when it is unknown whether an order was placed, the same card and amount repeat the same attempt, so
  CardsRelay ends up with one order. Any other Confirm is a new order. A new order is possible 10 seconds after CardsRelay's answer to the last one;
  Confirm says «Confirm in N s» meanwhile.
- **Unknown payment outcome:** counted as paid. The wallet user reads «Confirmation pending», goes on to the details, and
  is never offered to pay that order again. If the screen was left meanwhile, the details open without the notice.
- **App closed mid-payment:** the order already holds the transaction id, and the wallet links the two once it knows the
  transaction. An order that never got a transaction id is removed after 24 hours, the next time its wallet and network are active, and is never shown as a purchase.
- **Cancelled PIN:** nothing is sent, no error is shown and the choice stays.
- **Refusals:** each kind has the wallet's own text and either Close or Contact Support, which opens a draft to
  dash@support.cardsrelay.com and support@dash.org. The draft names the CardsRelay sign-in email, visible and editable,
  and holds no payment or refund address and no credentials. A pause for unpaid orders says how long is left when
  CardsRelay gives it.
- **Session ended before the PIN:** the screen closes to the merchant details, which say that nothing was sent.
- **Gift card details and history:** a bought card reads «Your gift card is on its way». Nothing is asked of CTX or
  PiggyCards for it. Showing the card itself is MO-1191.
- **Log:** one line per step with the order id, prices and transaction id. Never an address, the email, credentials, the
  attempt key or CardsRelay's raw text.
- **CTX and PiggyCards** order, pay and save as before.

## Acceptance criteria

- **AC-01, AC-02** One order and one payment of the exact quote, for a fixed and for a range card.
- **AC-03** A quote more than 0.5% higher needs the wallet user's yes.
- **AC-04, AC-05** An answer that is unsafe to pay, or an order that expired, sends nothing.
- **AC-06** The order carries the wallet's own refund address.
- **AC-07, AC-08, AC-09** A new attempt, the 10 seconds between orders, and the repeat of an unknown order.
- **AC-10** An unknown payment outcome counts as paid.
- **AC-11, AC-12** The order is saved before the payment and linked to it after an interruption.
- **AC-13** An order is paid only from the wallet and on the network it was placed for.
- **AC-14** The details and the history show a card on its way.
- **AC-15, AC-16** A text per refusal, and the support draft.
- **AC-17, AC-18** An ended session, no connection, a restoring wallet or too little Dash place no order.
- **AC-19** One log line per step, no private data.
- **AC-20** CTX and PiggyCards unchanged.

## Open

- The app orders one card at a time, so several cards per order and a partial refund are not shown.

## Operational notes

- **Release condition:** this reaches develop only together with MO-1191. Without it a wallet user pays and never sees the
  card in the app.
- **Database:** the migration `AddCardsRelayOrdersTable` (20261221120000) adds the table `cardsrelay_orders` at launch and
  changes no existing row.
- **Rollback:** revert the PRs. The table stays on devices that ran the migration and nothing reads it.
- Orders go to CardsRelay's staging server on testnet and to its production server on mainnet. No feature flag.
