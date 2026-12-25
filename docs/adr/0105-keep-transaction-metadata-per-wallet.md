# 0105 — Keep a transaction's metadata per wallet

- **Status:** Proposed
- **Date:** 2026-12-25
- **Deciders:** llbartekll (ADR author)

## Context

The tax category a user sets, the rate at the time of a transaction, its memo, service and icon are kept in the app's
own database, in one row per transaction. A device can hold several wallets, and a payment from one of them to another
is the same transaction in both. Setting it to "Expense" in the wallet that paid also changed it in the wallet that
received it, on the screen and in the CSV report. Removing a wallet left its rows behind.

The rows written so far do not say which wallet they came from.

## Decision drivers

- A category set in one wallet does not change another wallet.
- No category, rate or memo is lost in the upgrade, and none is assigned by a guess.

## Considered options

1. **One row per wallet and transaction; the old rows serve every wallet until it writes its own.**
2. **A separate table for the category only.** Smaller, but the rate and the memo keep the same fault.
3. **Give the old rows to the wallet that is active during the upgrade.** One rule for all rows, but wrong for every
   transaction of the other wallets.

## Decision outcome

**Chosen:** option 1.

- The key is the transaction and the wallet. The migration rebuilds the table and copies every old row with an empty
  wallet id.
- A wallet reads its own row, else the old one. It always writes its own row; the first write copies the old one, which
  stays as it is for the other wallets.
- The wallet is the one whose list the transaction was read from, never the active one. A payment that has just gone out
  and is not in the list yet belongs to the wallet that sent it.
- A rate recorded for the transaction in any wallet's row is used before today's: the wallet that receives a payment may
  list it days after the one that sent it.
- Removing a wallet deletes its rows, after the SDK has removed the wallet, so a removal that fails loses nothing. The
  rate, the icon and the service move to a row without a wallet: they describe the transaction, and a wallet restored
  later could not find them again. The category and the memo are gone. The rows without a wallet stay until the app is
  reset.
- The icon and the gift card or Coinbase label describe the transaction itself. They are still looked up by the
  transaction alone.

## Consequences

**Positive**
- The category, and the CSV report, follow the wallet.

**Negative**
- A change made before the upgrade still shows in every wallet, until each of them sets its own.
- An old row of a removed wallet cannot be told apart, so it stays. A wallet that is removed and restored shows the
  category from before the upgrade again, not a later one of its own. The same holds for an unconfirmed transaction that
  is removed and comes back.
- The hash, the rate, the icon and the service of a removed wallet's transactions stay on the device until a reset.
  Before, the whole row did.

**Neutral**
- The categories set for whole addresses are not touched: an address belongs to one wallet.

## Links

- Code: `TransactionMetadataDAO.swift`, `20261225150000_tx_userinfo_wallet.sql`
