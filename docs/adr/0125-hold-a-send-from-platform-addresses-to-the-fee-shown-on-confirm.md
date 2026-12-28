# 0125 — Hold a send from Platform addresses to the fee shown on Confirm

- **Status:** Proposed
- **Date:** 2026-12-28
- **Deciders:** llbartekll (ADR author)

## Context

[ADR-0043](0043-bind-the-fee-where-the-sdk-can-and-mark-the-rest-as-an-estimate.md) marks the fee of every send from
Platform addresses with "~", because no state transition carries a maximum fee. That is still true of the transition,
but the SDK now has a limit of its own. Its preflight picks the addresses for an amount and a recipient and returns the
most the network can charge. The transfer, the withdrawal and the shield take that figure as `maxFeeCredits` and are
refused before anything is signed when they would keep more for the fee.

The new Send did not use it for every route. A transfer to a Platform address was priced at a fixed 0.001 DASH and
checked against the balance of the classical addresses only. On protocol 16 the credits sit on post-quantum addresses,
and one post-quantum input costs more than that figure. A shield was priced at the pool fee alone, which is below what
the shield keeps, so it could not be held to the figure shown.

## Decision drivers

- Funds safety: the holder does not pay more than Confirm says.
- The layer that picks the inputs prices them; the app does not repeat its arithmetic.
- One rule for classical and post-quantum addresses, before and after protocol 16.
- The new Send and the internal transfer say the same about the same transition.

## Considered options

1. **Ask the SDK's preflight and hold the send to its figure.** Confirm shows "Up to" that figure.
2. **Keep the estimate and raise it for post-quantum inputs.** The app would have to know how many inputs of which type
   the SDK picks, and the fee would stay unbound.
3. **Show the lowest fee the network can take.** Closer to what most sends cost, but it is a floor, and a send held to it
   would be refused.

## Decision outcome

**Chosen:** option 1.

| Route | Where the figure comes from | Mark on Confirm | Held to it |
|---|---|---|---|
| Platform to Core | withdrawal preflight, plus the Core fee | "Up to" | yes, by the SDK |
| Platform to Platform | transfer preflight for the recipient | "Up to" | yes, by the SDK |
| Platform to Shielded | the reserve in the shield preflight | "Up to" | yes, by the SDK |
| Identity to Platform | the reserve the app keeps (0.002 DASH) | "Up to" | no |
| Platform to Identity | the fee seen on earlier top-ups | "~" | no |

- The preflight also decides whether an amount can be sent and what Max is. The balance total does not: one transfer
  spends one account and a limited number of addresses.
- The figure is rounded up to a duff, and the rounded figure is the limit. The preflight runs again on Confirm's Send,
  before the PIN; a higher fee refuses the send there.
- Identity to Platform keeps the reserve and the wording the internal transfer already has. The reserve is well above
  the fee the network takes, but neither the app nor the SDK refuses a transfer that costs more.
- Platform to Identity keeps "~". The SDK prices no such top-up
  ([dashpay/platform#3040](https://github.com/dashpay/platform/issues/3040)).

For the first three routes this replaces ADR-0043's statement that a send from Platform addresses cannot be bound. The
rest of ADR-0043 stands.

## Consequences

**Positive**
- A send from post-quantum addresses is priced for its real inputs.
- A higher fee ends in a refusal before the PIN or before signing, not in a larger charge.
- Max fills what the SDK can send, without a margin of the app's own.

**Negative**
- The figure is a ceiling, so most sends cost less than Confirm shows.
- Send asks the network while the holder types an amount to a Platform address, as it already did for a withdrawal, and
  shows no fee when the network cannot be reached.

**Neutral**
- If the SDK gets a price for a top-up from Platform addresses, that route moves to "Up to" under this rule.

## Links

- Feature summary: [external-send](../features/external-send/README.md)
- Issue: [dashpay/dashwallet-ios#1844](https://github.com/dashpay/dashwallet-ios/issues/1844)
- Related ADRs: [0043](0043-bind-the-fee-where-the-sdk-can-and-mark-the-rest-as-an-estimate.md),
  [0102](0102-judge-a-platform-recipients-address-type-by-the-proved-protocol-version.md),
  [0103](0103-spend-from-own-post-quantum-platform-addresses-before-showing-them.md)
