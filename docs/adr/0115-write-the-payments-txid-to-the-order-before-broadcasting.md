# 0115 — Write the payment's txid to the order before broadcasting

- **Status:** Proposed
- **Date:** 2026-12-21
- **Deciders:** romchornyi (ADR author)

## Context

The app can close after the Dash left and before the payment was linked to its saved order; the wallet must link them
later (AC-12). An order must also not be paid once it has expired, checked right before the first hand-over to the
network (AC-05), nor from another wallet or network (AC-13). `WalletSendService` builds and signs the transaction, asks
for the PIN and broadcasts in one call, so a caller has no place between the PIN and the broadcast. The transaction id is
known from the signing on.

## Decision drivers

- payment and order linked again in 100% of cases once the wallet knows the transaction.
- at most 1 payment per order.
- AC-07: an order whose payment failed never shows as a purchase.
- AGENTS.md: every spend goes through `WalletSendService`.

## Considered options

1. **Write the transaction id before the broadcast.** The send service runs a caller's last check between the PIN and
   the broadcast; it checks the wallet and network and the expiry, writes the id to the saved order, and checks them again
   with the expiry last, because the write takes time. After a crash
   the wallet looks for that transaction.
2. **Search by payment address.** After a launch or a sync, decode the wallet's transactions since the order was placed
   and look for an output to its payment address.

## Decision outcome

**Chosen:** option 1. The link is exact and is one indexed lookup, and the same step is where AC-05 and AC-13 need their
check. If the last check throws, nothing is broadcast.

- **Accepted or unknown outcome:** the order is marked paid and the purchase row is written.
- **Known not sent:** the network rejected it, the app refused before the hand-over (last check, PIN, offline, wallet
  changed, a failure of the app's own steps before the SDK took the transaction, a dust output below the minimum, the
  wallet's single send slot taken by another send, the wallet stopping), or the SDK's error carries the payment class
  `notSent`. The id is cleared, so a rejected transaction can never pass for a payment. The buyer sees the general "nothing
  was sent" text for a refusal that comes after the order was saved; only the check before the order names the busy send
  slot.
- **Any other error thrown by the broadcast** counts as an unknown outcome. The SDK throws one with the class `maybeSent`
  when the network took the payment and its answer could not be read.
- **App closed in between:** a reconciler looks for the id among the active wallet's transactions at launch, on a wallet
  or network change and when the sync is done; while such an order is waiting, also when the wallet stores new
  transactions. Found: marked paid and written like any purchase. An order already marked paid whose purchase lacks
  its row, service, category or icon gets them; a category the wallet user chose stays. It repeats safely.
- **Never found:** an order that holds a transaction id is kept, however old. «Fully synced» does not prove that the
  wallet has stored its transactions, so a paid order could look unpaid. An order with no
  transaction id was never handed to the network and is removed by the first pass for its wallet and network once it is 24 hours old. The cost: an app closed between
  writing the id and the broadcast leaves one order that is never shown, until its wallet is wiped, and that the
  wallet looks for again after each burst of saved transactions.

The transaction pays the order's payment address because it was built for it, so this meets AC-12's wording. The last
check is a new argument; other callers, PiggyCards among them, pass none and send as before.

## Consequences

**Positive**
- No scan of the history, and no guess: the wallet asks about one transaction it signed itself.
- Expiry, wallet and network are checked at the last possible moment, in one place.

**Negative**
- One more write that must succeed after the PIN; if it fails, the wallet user has entered the PIN for nothing.
- `WalletSendService`, which every send uses, gets a new argument.
- A payment that in fact was not sent can show as pending when the SDK cannot tell. That is preferred to paying twice.

**Neutral**
- A payment made outside this flow to the same address is not linked. The app never shows that address.

## Links

- Feature summary: [docs/features/cardsrelay-purchase/README.md](../features/cardsrelay-purchase/README.md) — AC-05, AC-07, AC-10, AC-12, AC-13
- Related: [0114](0114-save-cardsrelay-orders-in-their-own-table.md); ADR-0093 of the repository's log (PIN for the
  whole debit, checks repeated after it)
