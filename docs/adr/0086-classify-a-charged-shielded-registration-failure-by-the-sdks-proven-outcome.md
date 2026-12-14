# 0086 — Classify a charged Shielded registration failure by the SDK's proven outcome

- **Status:** Proposed
- **Date:** 2026-11-11
- **Deciders:** romchornyi (ADR author and author of the change)

## Context

A private registration pays for the identity from Shielded with one Type-20 state transition. When the network rejects it, the wallet must tell a charged failure apart from every other failure before it may say that money came back. In a charged failure the exit left the shared pool and its remainder went to the wallet's Platform Payment balance. An unknown outcome must never read as money returned.

In a block, Type 20 is rejected in two ways:
- **Free.** Minimum pool notes, anchor, nullifiers, pool balance, or the identity already existing: nothing is spent.
- **Paid.** A key-state check fails (a public-key hash already registered, a contract bound, an expired key): the spend is final and the rest is credited to the fallback address.

Both reach the client as the same consensus error on the result-wait stream. That stream comes from one DAPI node, with no proof behind it. Platform v5.1-dev (#5810) therefore stopped trusting it: every wait failure without a created identity is `ShieldedBroadcastUnconfirmed`, which leaves the wallet no charged signal at all.

dashpay/platform#5853 adds one. The wallet SDK reads two things with proofs, at the node the create went to:
- whether the transition's nullifiers are spent;
- whether its identity exists.

All spent, with the identity absent at or above the spending height, returns `PlatformWalletError.shieldedIdentityCreateInputsConsumed` (FFI code 91). The outcome means the create can never execute and created no identity. It makes no claim about the fallback address: for a create of two or more notes, the same notes spent by another transition (another device holding the keys) read the same.

The SDK reports it only from the create call. When those reads fail during the call (a lost connection after the create was sent), the call returns unconfirmed, and nothing later turns that into a proven outcome: a sync does not read it again, and the create's activity row is not marked with it (settling it later is dashpay/platform#6136).

## Decision drivers

- No raw technical error on screen, and never a "money came back" for an unknown outcome.
- The classification rests on proven state, never on a node's word or on a balance change alone.
- One owner for the rule: the SDK proves, the app maps a type.

## Considered options

1. **Classify in the app from the verdict text.** The first version of this decision: `shieldedBroadcastFailed` whose text starts with the result-wait prefix → charged. Rejected in review: a free in-block rejection carries the same text, and from #5810 that text no longer arrives.
2. **Type the consensus verdict in the SDK.** A charged variant chosen by the type of the consensus error. Rejected: it still trusts an unauthenticated verdict, the opposite of #5810.
3. **Classify by the SDK's proven outcome.** `shieldedIdentityCreateInputsConsumed` → charged; `ShieldedIdentityCreateUnconfirmedError`, or any other wallet error whose payment class is not `notSent` (the class Rust gives every failure) → unknown outcome; a `notSent` failure → not classified.

## Decision outcome

**Chosen:** the app treats a Shielded registration failure as charged only when the create call returns the SDK's proof that its inputs are spent and its identity was not created (option 3). A create the call left unconfirmed writes no record: it keeps the live confirmation warning, and after a relaunch the existing "interrupted" row. The record of a charged failure says "did not go through" and "checking where the money went". It states an amount only once the fallback address is seen to rise by an amount that can be the return ([ADR-0087](0087-measure-returned-funds-as-the-fallback-address-increase.md)). The one case the proof cannot rule out (another device spent the notes) therefore leaves the checking message while no such rise appears; a payment from elsewhere that lands in that range is the limitation ADR-0087 records.

## Consequences

**Positive**
- No text matching; a free rejection or an unproven verdict never writes a record.

**Negative**
- The app needs a platform pin with #5853 (merged on `v5.2-dev` as `8459589f6c`).
- A charged failure is recognised only when the proven reads succeed at the create's node during the call. Otherwise the app shows the live confirmation warning while it runs; after a relaunch the row reads "Registration was interrupted" until the name or its vote is found, the next registration starts or one succeeds. Neither states an amount.

**Neutral**
- If the notes were spent elsewhere, the row stays on the checking message, while no qualifying rise of the fallback address appears, until the next registration is about to pay, the wallet holds a name or one in a vote, or a registration succeeds.
- A create's `Confirmed` activity row is not read as success: a scan confirms the row from the outputs Platform's paid failure path appends.

## Links

- Feature summary: [docs/features/shielded-registration-failure/README.md](../features/shielded-registration-failure/README.md)
- Related ADR: [0087 — Measure returned funds as the fallback address increase](0087-measure-returned-funds-as-the-fallback-address-increase.md)
- Issue: #1265. Platform: dashpay/platform#5810, dashpay/platform#5853.
