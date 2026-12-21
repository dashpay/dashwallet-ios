# 0112 — Compute one CardsRelay price half a cent up and use it everywhere

- **Status:** Proposed
- **Date:** 2026-12-20
- **Deciders:** romchornyi (ADR author)

## Context

Today the price a buyer pays is computed three times from the face value and a discount fraction:
`DashSpendPayViewModel.costMessage` (`amount * (1 - savings)`), `GiftCardPaymentGuard.approve` (`price * (1 -
discount)`, the Confirm snapshot's `fiatAmount`) and `DashSpendConfirmationDialog.youPayAmount` (again), none of them
rounded, and the balance check converts the face value (`requestedDashDuffs` from `amount`). Spec AC-08 asks for a
CardsRelay price computed from CardsRelay's exact figure and rounded to the cent with a half cent up, used by the cost
line, the Confirm sheet and the balance check; AC-13 asks the balance check to count that price, since a premium card
costs more than its face value.

## Decision drivers

- Spec AC-08: one price, from the exact figure, half a cent up ($9.785 → $9.79).
- Spec AC-13: the balance check counts the price paid for CardsRelay ($10.15 for a $10 premium card).
- Spec AC-12: the Confirm sheet shows the price exactly as the Enter amount screen showed it.
- Spec AC-17 and §6 «No regression»: CTX's and PiggyCards' arithmetic and balance check stay as they are.

## Considered options

1. **One price, computed once** — `CardsRelayOffer` computes the price for an amount from basis points in `Decimal`,
   rounded half up to the cent; the view model's payable price is that value for CardsRelay and today's
   `amount * (1 - savings)` for CTX and PiggyCards; the cost line and `GiftCardPaymentGuard.approve` (snapshot) read it
   for every provider, the balance check reads it for CardsRelay only (CTX and PiggyCards keep counting the face
   value, AC-17), and the Confirm sheet shows the snapshot's price instead of recomputing it.
2. **Keep the fraction and round at display** — each place keeps multiplying the face value by the fraction and the
   formatters round; the balance check gets a separate CardsRelay fix.

## Decision outcome

**Chosen:** Option 1. One value read by three consumers cannot show $10.15 on the cost line and $10.14 on the
Confirm sheet, and the balance check counts exactly what was shown. Because the payable price for CTX and PiggyCards is
the same expression they compute today, their numbers do not change.

## Consequences

**Positive**
- The cost line, the Confirm sheet and the balance check agree to the cent for CardsRelay; one test proves it.
- The Confirm sheet stops recomputing a price, so it can only show what the snapshot holds.

**Negative**
- `GiftCardPaymentGuard.approve` and the Confirm sheet change their inputs for every provider, so the CTX and
  PiggyCards purchase tests must keep passing unchanged as the proof of no regression.
- The balance check now branches by provider (price for CardsRelay, face value for CTX and PiggyCards).

**Neutral**
- If MO-1189 shows CardsRelay rounds half to even, only the rounding mode in the offer changes (spec §8).

## Links

- Feature summary: [docs/features/cardsrelay-amount/README.md](../features/cardsrelay-amount/README.md) — AC-08, AC-12, AC-13, AC-17, §8 (third question)
- Related: [ADR-0110](0110-turn-the-live-merchant-details-into-one-pure-cardsrelay-offer.md)
