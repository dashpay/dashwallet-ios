# 0110 — Turn the live merchant details into one pure CardsRelay offer

- **Status:** Proposed
- **Date:** 2026-12-20
- **Deciders:** romchornyi (ADR author)

## Context

The Enter amount screen must answer, for a CardsRelay card, which denominations are listed, which can be chosen,
which are sold out or left out, whether a range is usable, what the savings are for any amount (a denomination's own
figure, the band with the lower savings at a shared edge, or the card's lowest savings) and what the price is. Today
each provider's answer is turned into screen state inside one long `switch` in
`DashSpendPayViewModel.updateMerchantInfo`, mixed with the `@Published` writes (CTX and PiggyCards). The same CardsRelay
answers are needed by the cost line, the Confirm sheet's snapshot, the balance check, the cart pruning after a re-read
(AC-11) and the load log line (AC-15).

## Decision drivers

- Spec §6 «Savings shown never above CardsRelay's figure»: 100% of cases, proven by unit tests over every mock shape
  (fixed with per-denomination savings, missing savings, sold out, range with bands, shared edge, no bands, premium).
- Spec AC-02, AC-02b, AC-05, AC-06, AC-10, AC-15: the same counts and outcome feed the screen and the log line.
- One choke point for a rule rather than a copy per consumer, so a fix to one reader reaches them all.
- §2: `CardsRelayMerchant` already carries the exact amounts as text and savings in basis points; nothing new is
  needed from the client.

## Considered options

1. **One pure value, `CardsRelayOffer`, built from `CardsRelayMerchant`** — it holds the outcome (orderable fixed,
   orderable range, unavailable, sold out, unsupported with its reason), the listed denominations with their state,
   the range limits, and answers savings, price, cart pruning and the log summary; the view model and every reader
   use only it. A kept entry with no usable card id gets `CardsRelayOffer.noCardId` (outcome unavailable, reason «no
   card id») without any call, so it reads as unavailable, not as a failed load.
2. **Another branch inside `updateMerchantInfo`**, as CTX and PiggyCards do — the rules are written straight into the
   view model's published state.

## Decision outcome

**Chosen:** Option 1. Every rule the spec states about CardsRelay amounts becomes testable without a view model, a
network or a wallet, which is how the 100% NFR is proven, and the five readers cannot drift apart because they read
one value.

## Consequences

**Positive**
- Every mock shape is a table-driven unit test on a plain value (`DashWalletTests/CardsRelay/CardsRelayOfferTests`).
- The cost line, the snapshot, the balance check, the pruning and the log line agree by construction.
- The view model's CardsRelay branch shrinks to «read, build the offer, publish it».

**Negative**
- One more type next to the CardsRelay client, and CardsRelay's path in the view model differs in shape from CTX's
  and PiggyCards'.
- The view model still maps the offer into its existing published fields (`denominations`, `denominationInventory`,
  limits), so the screens need no rework; that mapping is one more place to test.

**Neutral**
- CTX and PiggyCards could move to the same shape later; nothing here forces it.

## Links

- Feature summary: [docs/features/cardsrelay-amount/README.md](../features/cardsrelay-amount/README.md) — AC-02, AC-02b, AC-05, AC-06, AC-07, AC-10, AC-15, §6
- Related: [ADR-0112](0112-compute-one-cardsrelay-price-half-a-cent-up-and-use-it-everywhere.md) (the offer computes the price)
