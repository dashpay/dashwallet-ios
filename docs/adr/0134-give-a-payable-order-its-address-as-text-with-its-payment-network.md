# 0134 — Give a payable order its address as text with its payment network

- **Status:** Proposed
- **Date:** 2026-12-30
- **Deciders:** romchornyi (ADR author)

## Context

`CardsRelayPayableOrder` is what a payment is made from: an answer that passed every check. Today it carries
`paymentAddress: String`; `CardsRelayPurchase` stores that text with the saved order and hands it to the Core payment. A
shielded order needs a shielded address there, and the payable order must name the payment network it is to be paid on.
The purchase, the saved order and the future shielded payment all read this value.

## Decision drivers

- No Dash goes to an address of another kind than the one asked for.
- Everything a wallet user can do today stays the same.
- The part that pays a shielded order needs no change to the client.

## Considered options

1. **The address as text and a `paymentNetwork` field** — `paymentAddress` stays a `String`; the new field says how it is
   paid.
2. **A typed destination** — `.core(address)` or `.shielded(address, raw43)`, where `raw43` is the recipient's 43 bytes the
   SDK takes.

## Decision outcome

**Chosen:** option 1, the address as text next to its payment network. The purchase and the saved order keep reading the same text, so the Core path changes only where it
names Core. The app's shielded send (`ExternalSendExecutor`) takes the address as text and decodes it itself, so the bytes
of option 2 would be carried for nothing. The check has already read the text as an address of the named payment network,
whichever option holds it. For a shielded address that is its form and its Dash network; whether its key is a valid Orchard
one is known only to the SDK, which refuses an invalid one before anything is sent.

## Consequences

**Positive**
- Saving and paying a Core order are not touched.
- The pay part can hand the text to the existing shielded send.

**Negative**
- The compiler does not stop a caller from paying a shielded order through the Core payment. No Dash is lost then: the Core
  transaction builder refuses an address that is not a Core one before anything is broadcast. The purchase would still
  fail, so the part that pays a shielded order must choose the payment by `paymentNetwork` and test it.

**Neutral**
- A typed destination can still be added later; it would touch the purchase in two places, saving and paying.

## Links

- Summary: [cardsrelay-client](../features/cardsrelay-client/README.md)
- Related ADR: [0133](0133-keep-the-asked-and-the-read-payment-network-as-two-types.md)
