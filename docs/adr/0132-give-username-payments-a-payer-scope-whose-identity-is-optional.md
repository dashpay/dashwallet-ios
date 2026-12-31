# 0132 — Give username payments a payer scope whose identity is optional

- **Status:** Proposed
- **Date:** 2026-12-22
- **Deciders:** Roman Chornyi (owner)

## Context

The contact payment is prepared, re-checked at Send and recorded under `IdentityShieldedScope`: wallet, network, manager instance and an identity that is required. A payer without a username may have no identity at all, and today such a payment is refused as «could not be checked». Feature criterion AC-06 allows it from the Shielded balance, AC-14 requires a restart when the wallet, network or identity changes after review, and AC-11 keeps naming rows recorded before the first identity.

## Decision drivers

- Feature criterion AC-06, AC-07, AC-11, AC-14.
- `IdentityShieldedScope` is also held by the identity-shielded balance and Internal Transfer, which must keep requiring an identity.

## Considered options

1. **A separate payer scope** for username payments: wallet, network, manager instance, an optional identity and whether it has a registered username.
2. **Make the identity optional in `IdentityShieldedScope`** and handle its absence at every holder.

## Decision outcome

**Chosen:** option 1. It changes only the username payment's path. The Identity Shielded source still requires the identity scope and is not offered without it. Two payer scopes are equal only when all five fields are equal. A won vote or a name registered on an existing identity leaves the identity as it was, so the username field is what restarts the payment then. Records are stored per wallet and network, whichever identity paid, and History reads them all (amended 2026-12-30).

## Consequences

**Positive**
- The identity-shielded feature's state and screens are not touched.
- One comparison covers every change of AC-14.

**Negative**
- Two similar scope types exist; the username payment must not fall back to the identity scope for its own checks.

**Neutral**
- A payer with an identity but no username (a name still in a vote) has an identity in the payer scope and «no username»; the rules of AC-07 follow the username field.

## Links

- Feature summary: [Pay any username](../features/shielded-username-payments/README.md)
- Related ADR: [0130](0130-record-each-username-payment-under-its-spend-plans-nullifiers.md)

## Amendment 2026-12-29

`hasUsername` is unknown while the identity's names are not read. A payment is re-checked field by field, and a
username not read at either end is no change: only a username known at both ends and different starts it again.
