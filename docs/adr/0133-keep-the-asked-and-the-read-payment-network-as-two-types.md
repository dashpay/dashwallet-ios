# 0133 — Keep the asked and the read payment network as two types

- **Status:** Proposed
- **Date:** 2026-12-30
- **Deciders:** romchornyi (ADR author)

## Context

An order now has a payment network. The client asks for one of exactly two, Core or shielded. What it reads back can be
one of four things: Core, shielded, no payment network named, or one the client does not know; the last two have to stay
apart, and neither may be reported as Core or shielded. Two later parts read this value: following a shielded order, to
decide which orders have no Core transaction, and paying one, to choose what to ask for. Changing its shape later means
changing all three. The app already has a `PaymentNetwork` type, and it means the Dash network (mainnet, testnet, devnet), so the new names must not be confused with it.

## Decision drivers

- No Dash goes to an address of another kind than the one asked for.
- «Not named» and «not recognised» are two separate values that never stop the order from being read.
- A new variant must fail to compile until someone decides it (no wildcard arm).
- The tracking and pay parts need no change to the client.

## Considered options

1. **Two types** — `CardsRelayPaymentNetwork { core, shielded }` for the request and the payable order, and
   `CardsRelayOrderNetwork { core, shielded, notNamed, unrecognised }` for what an answer says.
2. **One type and an optional** — `CardsRelayPaymentNetwork { core, shielded, unrecognised(String) }`, with `nil` on the
   order for «not named», as the client reads a card's `redeemType`.

## Decision outcome

**Chosen:** option 1, one type for what is asked and another for what is read. A request for an unrecognised payment network cannot be written, so it needs no runtime check, no
error and no test. A reader of an order has to name «not named» itself, where an optional invites `?? .core`, the exact
mistake that must not happen to a shielded order. The two types meet in one function, which says whether an order's payment
network is the one asked for: «not named» counts as Core for a Core order only.

## Consequences

**Positive**
- The rule «payable only on the payment network asked for» lives in one exhaustive function instead of in every caller.
- The tracking part's `switch` must decide all four values.

**Negative**
- Two similar types, and one place that compares them.
- It differs from the client's other open values, which keep CardsRelay's text in `unrecognised(String)`. Here the text is
  dropped, so a log or a debugger shows only that the value was not recognised.

**Neutral**
- A third payment network at CardsRelay would be one new case in each type.

## Links

- Summary: [cardsrelay-client](../features/cardsrelay-client/README.md)
- Related ADR: [0134](0134-give-a-payable-order-its-address-as-text-with-its-payment-network.md)
