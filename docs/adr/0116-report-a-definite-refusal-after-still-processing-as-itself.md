# 0116 — Report a definite refusal after a still-processing answer as itself

- **Status:** Proposed
- **Date:** 2026-12-21
- **Deciders:** romchornyi (ADR author)

## Context

`CardsRelayAPI.placeOrder` repeats an attempt while CardsRelay answers that it is still processing it. Today every failure
after such an answer is reported as `orderMayExist`, a definite refusal such as «sold out» included. AC-15 asks for the
opposite: CardsRelay returns an existing order for the same key, so a refusal of the order itself means that there is
none, and the wallet user should read the reason. A lost connection, a request limit or an ended session after such an
answer stays unknown. The client also reads the newer code `UNPAID_ORDERS_BLOCK` as an unknown answer.

## Decision drivers

- AC-09, AC-15: unknown and refused lead to different messages and different next steps.
- The client's README: its rules are kept in one place, so that screens build none of their own.
- The no-wildcard rule: a new error must be placed in one of the two groups by whoever adds it.

## Considered options

1. **Change the client's rule** — after a still-processing answer a definite refusal of the order is thrown as itself;
   everything else stays `orderMayExist`.
2. **Unwrap in the purchase** — leave the client, and let `CardsRelayPurchase` look into `orderMayExist(after:)` and treat
   definite refusals as refusals.

## Decision outcome

**Chosen:** option 1. The client alone knows which answers it saw, and `orderMayExist` then means what its name says for
every caller. One exhaustive function names each `CardsRelayError` as a definite refusal of the order or not. The unpaid
orders pause becomes a case of its own and is a definite refusal.

## Consequences

**Positive**
- On the first call of an attempt the purchase reads one fact: `orderMayExist` or not.
- For a repeat, whose earlier call the client does not know, the purchase asks the same function: only a definite refusal
  of the order ends an attempt that is already unknown. A request limit leaves it unknown.

**Negative**
- The client's tests for failures after a still-processing answer change with the rule, and so do its README and the
  sentence in ADR-0095 that no new attempt is offered while the order may exist (the author's decision).

**Neutral**
- If CardsRelay ever refused a repeat of an order it did place, that unpaid order would expire by itself in 30 minutes.

## Links

- Feature summary: [docs/features/cardsrelay-purchase/README.md](../features/cardsrelay-purchase/README.md) — AC-09, AC-15
- Related: ADR-0095 of the repository's log
