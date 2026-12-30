# CardsRelay redemption: show the card and what happens to its order

**Owner:** romchornyi · MO-1191 (epic MO-1181), stacked on the CardsRelay purchase PRs · Decisions: [ADR-0117](../../adr/0117-keep-what-cardsrelay-answered-in-its-own-table-keyed-by-the-payment-txid.md) what CardsRelay answered is kept in its own table; [ADR-0118](../../adr/0118-check-the-order-in-its-own-object-that-writes-to-the-store-the-screen-reads.md) the order is checked in its own object; [ADR-0119](../../adr/0119-derive-the-refund-label-from-the-stored-read-through-its-own-provider.md) the refund title is derived from the stored answer; [ADR-0120](../../adr/0120-encode-itf-code-39-ean-13-and-upc-a-in-the-app.md) four barcode formats are drawn in the app

## Why

After a CardsRelay purchase the wallet only said that the card was on its way: nothing read the order, so no card ever
appeared and nothing was said about a payment that was too small, an order that ended or money that was returned.

## What changed

- **The card** is shown on the existing gift card details: number, PIN, a barcode drawn in the app (Code 128 A and B,
  ITF, Code 39, PDF417, EAN-13, UPC-A, QR), a redeem link (opened only if it is `https` and names a site) and a challenge
  code. A barcode that cannot be drawn is shown as text, never in another format.
- **While there is no card** the barcode's place says what is happening: on its way (and «taking longer than usual» after
  30 seconds), payment too small, expired, cancelled, refund on its way, payment returned, or rejected. Nothing offers to
  pay again.
- **Checking** happens only while the card screen is open and the app is active: every 2 s for the first 30 s, then every
  15 s, and never faster than CardsRelay asks. It stops on a card and on a refunded answer, and a stored card is never
  asked about again. The order is asked about only under its own wallet and network.
- **Refund payment:** the incoming payment is titled «Gift card refund · merchant» in the history, by the transaction
  CardsRelay names, or, when it names none, by the one incoming payment that fits the order's refund address, time and amount (what arrived
  at that address is the paid amount less at most a network fee).
- **Contact Support** is on every state and opens an email draft with the order, payment, merchant, amount, state or code,
  app version and sign-in email. It goes to dash@support.cardsrelay.com and support@dash.org. It never holds a card
  number or PIN. Without a mail app a dialog gives the addresses.
- **Order help** is offered in every state once the order id is known and opens CardsRelay's page of that order
  (`cardsrelay.com/order-help?orderId=…`) in the browser. A device that cannot open it gets the link copied and a
  short message.
- **CTX and PiggyCards** look and behave as before.

Migration `20261222120000` adds the table `cardsrelay_order_reads` and an index on the saved orders' transaction id. Not
settled: CardsRelay's refund time, orders with several cards, a barcode's scan at a till. The stack
reaches develop only as a whole.
