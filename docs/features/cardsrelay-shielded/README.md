# CardsRelay orders paid from the shielded balance: follow the order to its card

**Owner:** romchornyi · epic MO-1181, stacked on the PR that lets the client place such an order · Decisions: [ADR-0135](../../adr/0135-tie-a-shielded-order-to-its-payment-by-the-notes-it-spends.md) an order is tied to its payment by the notes the payment spends; [ADR-0136](../../adr/0136-keep-shielded-answers-in-the-same-table-under-the-order-id.md) answers about both kinds of orders share one table; [ADR-0137](../../adr/0137-name-a-purchase-by-a-transaction-or-a-shielded-order.md) a purchase is named by a transaction or by a shielded order; [ADR-0138](../../adr/0138-store-the-payment-state-and-write-it-in-one-place.md) the payment state is stored and written in one place; [ADR-0139](../../adr/0139-give-the-pay-part-three-separate-calls.md) the pay part gets three separate calls

## Why

A CardsRelay order can be placed for a payment from the shielded balance. Such a payment has no Core transaction, and
everything the app kept about a gift card purchase hung on one: the saved order, the received card, the title in the history
and the way back to the card. The buyer would have seen a plain «Sent» and never the card.

Nothing here is reachable by a wallet user yet: the part that pays such an order comes separately.

## What changed

- **History:** the payment of a saved order is titled «Gift card · merchant» with a «Shielded» pill and the merchant's icon, and
  a tap opens the card. The gift card filter finds it. A row belongs to an order when the address, the spent notes and the
  time of the start fit; of several such rows the earliest is the order's. Another payment to the same address stays «Sent», and so does a row the SDK rebuilt during a sync.
- **Card screen:** the same screen, texts and pace as for a Core purchase, with «Payment method: Shielded balance». Details of
  the payment are offered only while the history has it. No transaction id is shown.
- **Payment state:** an order counts as paid only on a confirmed payment, on a send that ended as sent, or on CardsRelay's
  word. Until then the screen says that the payment is being checked and that the card should not be bought again. A payment that
  did not go through says that the Dash stayed in the shielded balance. Neither offers to pay again.
- **App start:** possibly paid orders of the active wallet are asked about once, after the wallet was opened and its history
  was compared with them.
- **Refund:** the incoming payment is titled «Gift card refund · merchant» only when CardsRelay names its transaction. Otherwise
  it stays a plain incoming payment.
- **Contact Support:** the email names the payment method in place of a transaction id. While another wallet or network is active it names nothing of the order.
- **Clean-up:** an order that was saved and never started is removed after 24 hours. A started one is kept until its wallet is
  wiped.
- **Logs:** a line for a saved order, for each change of the payment state with its source, and for the checks. No address,
  amount or note.
- **One state for one order:** a stored refund is final, and so is a stored card unless it is refunded. A late answer that says
  less no longer takes them away. This holds for Core orders too.
- **CTX, PiggyCards and Core orders** otherwise look and behave as before.

Migration `20261231120000` rebuilds `cardsrelay_order_reads` so that the transaction id may be missing, copies every row, and adds
the payment columns to `cardsrelay_orders`.

## What the part that pays must do

`CardsRelayShieldedOrders` is the only way in: `save`, `start`, `report`.

1. Call `save`, then ask for the PIN, then `start`, then hand the payment to the SDK, then `report`. A refused `start` sends
   nothing.
2. Send exactly the plan whose nullifiers were given to `start`. If the SDK then refuses the plan, report `notSent`. The order
   cannot be started again; buying the card needs a new order.
3. Check the wallet, the network and the order's expiry before `start`. These calls do not judge them. Check the wallet and
   the network also right before and right after `save`: one that comes after a wipe would leave the order on the device.
4. Report `notSent` only when it is known that no Dash left. Any doubt is `unclear`.
5. Show the state `report` returned, not the result passed in.
6. Never read `ResultNotSaved` as a failed payment, and never offer to pay the order again.
7. Log no Dash amount of a shielded order. `CardsRelayPurchaseLog.Step.orderPlaced` and the description of
   `CardsRelayPayableOrder` hold one.

It needs an SDK whose spend plan names its nullifiers (platform#8110).

Not settled: nothing was paid on testnet through these calls yet; after a reinstall the row reads «Sent» and the card cannot
be reached from it. The rule that ties a payment to its notes is also on the branch of the username payments (MO-1238); whichever
is merged second removes its copy.
