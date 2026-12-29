# 0114 — Save CardsRelay orders in their own table

- **Status:** Proposed
- **Date:** 2026-12-21
- **Deciders:** romchornyi (ADR author)

## Context

An order must be on the device before any Dash is sent for it (AC-11), with its payment address, refund address, savings,
merchant, card value, wallet and network. The app keeps bought cards in `gift_cards` of `store.db`. Its primary key is
the payment's transaction id, it has no wallet or network, its DAO logs write errors without reporting them, and
`create` replaces the whole row. Pull requests #1542 and #1544, both open, add a column to it.

## Decision drivers

- 0 paths that send Dash with no saved order, so a failed write must be seen.
- AC-13: an order belongs to one wallet and network, and wiping the wallet deletes it.
- AC-14: the order id, refund address and savings stay after a card is later stored for the purchase.
- AC-20: CTX and PiggyCards purchases are saved as before.

## Considered options

1. **A table of its own**, `cardsrelay_orders`, keyed by the order id. Once paid, the purchase also gets a normal
   `gift_cards` row.
2. **More columns in `gift_cards`**, with the row written once the transaction is signed and its id is known.

## Decision outcome

**Chosen:** option 1. The order exists before its transaction, so it has a key of its own, a wallet, a network and a store
whose errors stop the purchase. The history and the gift card details keep reading `gift_cards` and need no new source.
The CardsRelay row there has no note: the order id is only in `cardsrelay_orders`, and the details poller, which starts
from the note, never sends it to CTX.

Deleting a wallet deletes its orders, and with them the `gift_cards` rows and metadata of the transactions they are
linked to. This runs only after the wallet's deletion succeeded, on the full wipe and on the removal of one wallet.
The wipe is recorded before it begins, as one file per wallet in a folder that no backup contains. If the deletion of the orders fails, it is
repeated on every pass of the reconciler for the recorded wallets that are gone, and only when the list of wallets could
be read. At launch the record of a wallet that is on the device is forgotten. A wallet that is missing with no
recorded wipe keeps its orders, also when the whole app is wiped: after a move to a new phone from a backup the database is there and the recovery phrases
are not, and restoring the phrase must bring the purchases back.

What the record means: the wipe began while the wallet's recovery phrase was on this device.
The phrase is the evidence, not the list of wallets that will be deleted: the SDK's own store comes back with a backup, so the SDK
loads the missing wallet without its phrase and the wiper deletes it there too. The filter sits in `recordWipe`, which
every path calls before its first deletion, and nothing is recorded when the list of phrases cannot be read. Once a wallet's
deletion succeeded, `deleteOrders` records that wallet's ids on every network without the filter, so that a failed deletion of
its orders is repeated. The sign-out from CardsRelay
keeps the wider list. Accepted:

- When the record cannot be written, the wipe goes on: removing a wallet matters more than its order history. This run
  still deletes the orders, a repeated wipe writes the record again, and only an app closed in between leaves them.
- A full wipe keeps the orders of the same recovery phrase on another network when that network's phrase entry is not on the
  device. They are shown to nobody and come back with the phrase. Removing one wallet deletes them on every network.
- The record of a failed wipe stays until the next launch. It deletes nothing while the phrase is there.
- A merchant icon that is still downloading when its wallet is wiped can write one metadata row, without the merchant, after the deletion. So can
  a wipe that comes while an interrupted purchase is being linked, when deleting the rows just written fails too.
- When deleting the orders failed and the same recovery phrase is restored before the next try, the orders come back with it.
- When the list of phrases cannot be read at the moment a full wipe records, that wipe leaves the saved orders. No later pass finds them; they are shown to nobody and come back with the phrase.
- When one wallet is removed and its id on another network has no phrase entry, an app closed before the orders are deleted, or a
  removal that ends with an error after the deletions, leaves that network's orders.
- A full wipe clears the metadata of every transaction, also of a wallet that is only missing, as it did before this feature. The
  purchase comes back with the phrase, but a category the wallet user chose for it is «expense» again.

## Consequences

**Positive**
- Independent of #1542 and #1544; the shared table's schema and DAO are not changed.
- A card stored later by MO-1191 cannot overwrite the order's data.

**Negative**
- A paid purchase is in two tables. The order's row is written first and is the one to trust; the reconciler of
  [0115](0115-write-the-payments-txid-to-the-order-before-broadcasting.md) adds a missing `gift_cards` row, also when
  the order is already marked paid.

**Neutral**
- Its rows carry a wallet and a network, as those of `platform_address_activity` do.

## Links

- Feature summary: [docs/features/cardsrelay-purchase/README.md](../features/cardsrelay-purchase/README.md) — AC-11 to AC-14
- Related: [0115](0115-write-the-payments-txid-to-the-order-before-broadcasting.md)
