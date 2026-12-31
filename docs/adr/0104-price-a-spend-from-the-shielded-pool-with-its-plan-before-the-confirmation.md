# 0104 — Price a spend from the shielded pool with its plan before the confirmation

- **Status:** Proposed
- **Date:** 2026-12-25
- **Deciders:** llbartekll (ADR author)

## Context

A spend from the shielded pool pays a fee that grows with the number of notes it spends. The confirmations showed an
estimate for the smallest spend and a total equal to the amount, so the balance could drop by more than the total the
user confirmed ([#1209](https://github.com/dashpay/dashwallet-ios/issues/1209)). The SDK can now plan a spend: it names
the notes it would select and their exact fee, and it runs exactly that plan or refuses before anything is reserved or
sent.

The rules for which fee and total each route shows were written twice, in the internal transfer's view model and in the
Send confirmation, and the two had drifted apart.

## Decision drivers

- What leaves the balance is what the confirmation said.
- A figure the app cannot stand behind carries a mark, and a total is never below the debit without one.
- The PIN covers the whole debit
  ([ADR-0093](0093-ask-for-the-pin-on-the-confirmations-send-for-the-whole-debit.md)).

## Considered options

1. **Plan at Continue, spend that plan.** Exact fee and total; the confirmation opens after the notes are read.
2. **Keep the estimate and rename the total to what the recipient receives.** No plan needed, but the debit stays
   unknown to the user although the SDK knows it.
3. **Plan when the confirmation is on screen.** It opens at once, but its figures appear later and Confirm has to wait
   for them.

## Decision outcome

**Chosen:** option 1.

- Continue plans the spend for Shielded to Core, to Platform, to a shielded address and to the wallet's identity. The
  confirmation shows the plan's fee and total without a mark. When the notes cannot be priced it does not open, and the
  line under the amount says why. The identity's top-up sheet, which has no separate confirmation, prices the amount on
  screen and keeps its button off until it has the price.
- A withdrawal is planned for its own address with the Core fee on top of the amount, because the recipient receives the
  amount entered.
- A spend from the pool takes the plan the user confirmed. Without one it is refused; no path falls back to an estimate.
- The spend is planned again right before the PIN and right after it. Other notes for the same total are taken over,
  because the user confirmed the total. Another total refuses the spend, and the next confirmation shows the new figures.
- The top-up of an existing identity before its username is registered confirms the amount, the fee and the total too,
  but as limits: what the identity is short of is read again from Platform after the PIN and can have shrunk. A smaller
  amount or fee is spent; a larger one is refused.
- That top-up is refused, from any source, while an earlier one from the pool to the same identity has no known result.
- `TransferCost` is the one place that turns a kind of spend into its fee, its total and their marks, for both screens:
  no mark for a figure that is charged, "Up to" for a limit the SDK holds the spend to and for the reserve in the
  next point, "~" for the app's estimate and "≈" for a drain of the whole balance.
- A transfer from the identity to Platform shows as "Up to" the reserve the app holds back for its fee, 0.002 DASH. The
  SDK has no estimate for it. The protocol's minimum fee, shown before, is below what is charged: 0.000065 DASH against
  0.0001 on testnet and 0.00031 at protocol version 16. The reserve is the app's own margin; nothing holds the transfer
  to it.
- The update that adds an identity's DashPay keys shows "Up to" the same 0.002 DASH for the same reason. The figure
  shown before, 0.000131 DASH, was the minimum fee; 0.00059 DASH was charged on testnet and 0.00084 at protocol
  version 16.
- A withdrawal from the identity to Core, and a top-up of it from Platform or Core, stay estimates: the SDK reports no
  fee before those calls. Their totals now carry "~", and count the fee in where it is paid on top of the amount.
- Max and the check that the balance covers an amount keep reserving for the most expensive spend.

## Consequences

**Positive**
- On the four routes from the pool the total equals the drop of the shielded balance, to the duff.

**Negative**
- Continue waits for the notes to be read.
- An amount just below the balance can still be held back by the reserve although its plan would fit.

**Neutral**
- The spend is planned three times. A plan reserves nothing, so the repeats have no effect on the notes.

## Links

- Related ADRs: [0093](0093-ask-for-the-pin-on-the-confirmations-send-for-the-whole-debit.md),
  [0103](0103-spend-from-own-post-quantum-platform-addresses-before-showing-them.md)
