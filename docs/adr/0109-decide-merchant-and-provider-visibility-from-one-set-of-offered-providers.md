# 0109 — Decide merchant and provider visibility from one set of offered providers

- **Status:** Proposed
- **Date:** 2026-12-12
- **Deciders:** romchornyi (ADR author; the filter question below decided by the owner)

## Context

Which gift card providers a wallet user can be offered depends on the build (`PIGGYCARDS_ENABLED`), the region
(PiggyCards restricted) and, with this story, the network (CardsRelay on testnet and mainnet). Today that fact is read in
four places: two PiggyCards-only exclusion clauses in `MerchantDAO.merchantQueryFilter`, the three SQL variants of
`MerchantDAO.enrichedWithGiftCardProviders`, `POIDetailsViewModel.setupProviders` (through
`GeoRestrictionService.shared`), and the network inside `GiftCardProviderInfo.init`. The list filter knows only the
pair CTX/PiggyCards (`hasCTX != hasPiggy`). MO-1185 AC-10 needs a PiggyCards + CardsRelay merchant hidden where CardsRelay is not offered
while PiggyCards is restricted, which today's clause (keep any merchant with a row `!= 'PiggyCards'`) cannot express,
and AC-02 needs a third provider option.

## Decision drivers

- MO-1185 AC-10, AC-07: a merchant with no provider offered to this wallet user is absent from list and search; a
  provider not offered is never a row.
- MO-1185 AC-02: «CardsRelay gift card» as a third option; a subset of options shows merchants with at least one chosen
  provider; a disabled CardsRelay entry still matches (replaced by «Revision: MO-1183»).
- MO-1185 AC-11: every existing CTX/PiggyCards filter combination returns the same merchants
  for the same data, apart from the differences MO-1185 AC-11 names.
- Merchant list and search speed: a page within 110% of develop's median.
- AGENTS.md guardrail 1 (never copy-then-adapt): one choke point for the rule, not a copy per reader.

## Considered options

1. **One set of offered providers** computed once per query from build flag, region and network, read by the SQL
   visibility clause, the enrichment's row selection and the merchant details; the filter's options come from the
   same provider list.
2. **CardsRelay clauses beside the PiggyCards ones** — keep today's clauses verbatim, add a mainnet CardsRelay-only
   exclusion and a «PiggyCards + CardsRelay while restricted» exclusion, and a third boolean in the filter.
3. **Filter each fetched page in Swift** by the offered set, leaving the SQL as it is.

## Decision outcome

**Chosen:** Option 1, one set of offered providers. Option 2 needs a new clause for every combination of providers
and still copies the region and network rule into each; option 3 trims pages after the `LIMIT`, and the list stops
paging when a page comes back shorter than its limit (`PointOfUseListModel.hasNextPage`), so merchants would be
lost.

How it is applied:

- **One mapping of provider text.** `GiftCardProvider` owns its explore ids (lowercased aliases, e.g. «piggy cards»);
  both `GiftCardProviderInfo.init` and the SQL use it, and SQL compares `lower(provider)`.
- **One snapshot per query.** An `OfferedGiftCardProviders` value (an exhaustive `switch` over `GiftCardProvider`;
  an injectable initializer for tests) is taken once per DAO call and passed to `merchantQueryFilter` and
  `enrichedWithGiftCardProviders`; the region is read through the same `isPiggyCardsGeoRestricted()` the DAO uses
  today, off the main actor. `POIDetailsViewModel` reads the same type instead of `GeoRestrictionService.shared`.
- **Visibility (revised 2026-12-22, see «Revision: MO-1183»).** A gift card merchant is hidden when it has rows of
  known providers and none of them is both offered and active. A merchant with no provider rows, or with a row of a
  provider text the app does not know, stays. This replaces both PiggyCards-only clauses.
- **Enrichment.** One query selects the merchant's rows of offered providers only, with `active`, ordered by row id
  (the order the one-CardsRelay-entry picker's «first in the explore data» needs). On devnet the list label therefore never takes
  CardsRelay's savings.
- **Filter (owner decision, 2026-12-12; revised 2026-12-19 in the self-review).** `SpendingOptions` gains
  `.cardsRelay`. The filter's provider options are the providers offered to this wallet user (CTX; PiggyCards with the
  flag and outside a restricted region; CardsRelay on testnet and mainnet), so the filter holds no state the wallet user cannot
  see. The subset clause applies when the checked provider options are not all of the
  options; it keeps merchants with an active row of a checked provider, plus Dash merchants when «Pay with Dash»
  is checked (revised 2026-12-22). A saved filter that names a provider not offered reads as the same
  filter without it, and one left with no option reads as «Pay with Dash», as unchecking the last option does
  (`OfferedGiftCardProviders.offeredPaymentTypes`, read by the merchant query, the filter screen and the list's
  summary; owner, 2026-12-19, confirmation pass: a PiggyCards-only filter applied before the region check
  returned had left an empty list). Develop kept a hidden PiggyCards option, always checked, in a restricted region; three
  self-review passes found defects in that state (a PiggyCards + CardsRelay merchant listed with CardsRelay
  unchecked; an empty list with every visible option unchecked; a filter that looks the same giving another list
  after a flip), so the owner chose to remove it. In a restricted region therefore: «Pay with Dash» on with every
  provider option unchecked lists Dash merchants only; CTX checked alone on devnet is every option and lists every
  gift card merchant that has an active offered entry («Revision: MO-1183»); no merchant is listed through its
  PiggyCards row.
- **Link-redeemed merchants.** The `redeemType != 'url'` clause of MO-1185 AC-01 is gone: develop removed it in #1541
  (link gift cards open in an in-app browser), so a link-redeemed merchant is listed for every provider.

## Revision: MO-1183 (owner, 2026-12-22)

MO-1183 asks that the CardsRelay filter list only merchants with an active CardsRelay entry. On the testnet explore
v5 database 227 of 238 CardsRelay rows are disabled, and 140 gift card merchants had no active provider at all.
The owner decided the rules below for every provider. They replace MO-1185 AC-02's «a disabled CardsRelay entry
still matches» and change what AC-11 allows for CTX and PiggyCards.

1. A provider option matches only an active row.
2. A gift card merchant with no active offered provider is absent from list and search.
3. A provider subset narrows the list with «Pay with Dash» checked too.
4. The list's discount label and the «Discount» sort use the shown entries of the providers in the filter (the
   checked ones, or all offered when none is checked), falling back to the merchant's own value when it has none. With only «Flexible» or only
   «Fixed» checked, only the shown entries of that card type count.
5. «Flexible» / «Fixed» read the card type of those same entries, with the same fallback. `min-max-major` is
   flexible, as the details and pay screens read it.

The shown entry is one active row with savings and card type per merchant and provider: the row
`CardsRelayEntryPicker` keeps for CardsRelay, the highest savings (then the first) for the others. SQL selects it
once per query; the same «active with savings and type» condition decides matching and visibility.

Measured on the testnet v5 database (median of 10, simulator): the «Discount» sort stays within 110% of #1731;
a page under «Flexible» or «Fixed» takes about 62 ms against 39 ms.

Cost: a merchant whose only entry is disabled cannot be opened, so its «Temporarily unavailable» row is seen only
on merchants that also have an active provider. It returns with the next explore database that enables the entry.

## Consequences

**Positive**
- The rule «who can be offered» lives in one type; a fourth provider changes one
  `switch`; the CardsRelay servers are set apart, in `CardsRelayConstants.baseURL(for:)`, and a test keeps the two in
  step.
- AC-10's PiggyCards + CardsRelay case falls out of the visibility clause; the list label on devnet stops seeing
  CardsRelay.
- A simulation over the testnet database without CardsRelay rows found all 14 CTX/PiggyCards filter
  combinations (restricted on and off) identical to develop under this design, before «Revision: MO-1183».

**Negative**
- Today's CTX/PiggyCards SQL lines are rewritten, and no test covers `merchantQueryFilter` today, so AC-11 needs a new
  golden test: the ordered merchant ids of every Dash/CTX/PiggyCards combination × restricted on/off × segment,
  recorded with develop's rules and asserted on the branch, each allowed difference as an explicit id set.
- The filter view model's per-provider booleans become a set (`togglePaymentMethod`, `hasChanges`,
  `isAtDefaultSettings` rewritten).
- In a restricted region the filter no longer reproduces develop's results, which came from a hidden, always-checked
  PiggyCards option (owner, 2026-12-19). The golden test asserts that a restricted filter naming PiggyCards reads as
  one without it, and names the lists that differ from develop's recording.
- `GiftCardProviderInfo` no longer hides CardsRelay by itself; a merchant built outside the DAO must be filtered by
  the snapshot.

**Neutral**
- The subquery is materialised once per query; measured at 98–111% of develop on a noisy host, which is not proof:
  the performance test (`MerchantQueryPerformanceTests`) decides.
- The region still changes asynchronously; pages already loaded stay as they were, as today.
- The testnet database of 1 December has no merchant with CardsRelay and another provider, none without provider rows
  and no disabled entry; those cases need synthetic fixtures.

## Links

- Jira: MO-1185 (CardsRelay merchants in search, filter and merchant details); the AC numbers above are its acceptance criteria.
- Related: [ADR-0099](0099-sign-out-of-cardsrelay-through-its-own-throwing-call.md) (the CardsRelay sign-in this feature builds on)
