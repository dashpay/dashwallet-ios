# CardsRelay enter amount: choose an amount CardsRelay sells now and see its real price

**Owner:** romchornyi · Introduced in the PR listed below · Decisions: [ADR-0110](../../adr/0110-turn-the-live-merchant-details-into-one-pure-cardsrelay-offer.md) one pure CardsRelay offer from the live merchant details; [ADR-0111](../../adr/0111-gate-cardsrelays-pay-on-a-load-state-of-its-own-and-re-read-it-on-every-appearance.md) Pay gated on a load state of its own, re-read on every appearance; [ADR-0112](../../adr/0112-compute-one-cardsrelay-price-half-a-cent-up-and-use-it-everywhere.md) one CardsRelay price, half a cent up, used everywhere

## Why

CardsRelay is the third DashSpend gift-card provider (epic MO-1181). CardsRelay merchant details (MO-1185)
made CardsRelay a provider a wallet user can find and choose, but «Buy» stayed off: the Enter amount screen knew
nothing of CardsRelay's amounts or savings. CardsRelay sells three shapes of card — fixed denominations, some sold out
but still listed; ranges whose savings depend on the amount, in bands; and premium cards priced above face value —
and at launch an order is for exactly one card.

The sharpest risk this closes: on today's screen a refused load is cleared by the next edit or network change,
which would re-enable Pay on the explore data. For CardsRelay, Pay now depends only on live merchant details that
loaded successfully (AC-10), and the balance check counts the price, not the face value (AC-13).

## What changed

- **Buy:** a signed-in wallet user taps «Buy» on a CardsRelay merchant and the Enter amount screen opens. A
  signed-out one signs in first and lands straight on Enter amount, with no second tap. A sign-out closes the screen,
  as for CTX and PiggyCards.
- **Live details only:** the screen reads `GET /merchants/{id}` for exactly the CardsRelay entry the merchant details
  kept (a card sold both ways shows its range card). Until they arrive it shows only that it is loading — no list,
  limits or savings from the explore data.
- **Fixed cards:** the existing denomination list in CardsRelay's order, capped at one card: after one card every
  add control is off and the panel says «One card per order». A sold-out denomination is listed with its add control
  off. Non-whole and $0-or-below denominations are left out, as for CTX and PiggyCards.
- **Range cards:** the existing amount input with Min/Max from the live details, both inclusive.
- **Savings and price:** each amount uses its own figure — the denomination's savings, or the band covering the
  amount (the lower one at a shared edge), else the card's lowest savings. The price is computed from CardsRelay's
  exact figure, rounded to the cent with a half cent up, and that one price feeds the cost line, the Confirm sheet
  and the balance check. A premium card reads «(1.5% premium)» and, on the Confirm sheet, «Premium 1.5%».
- **Cannot buy:** a card that is disabled, sold out, could not be loaded, or answers in a shape the wallet cannot use
  (unknown card type, an invalid range, savings of 90% or more) explains why and keeps Pay off; no edit, network or
  balance change turns it back on. Once the Confirm sheet was opened, also after Cancel, a failed read leaves the form with Pay off, except to
  repeat a card whose order is unknown while the last answer still offers its amount (ADR-0111). A card that was already sold out or unavailable has no form to leave: the
  screen says that the details could not be loaded.
- **Re-reads:** the details are read again on every appearance (opened, back from the background, back from the
  Confirm sheet) and when the network returns after a failure. Pay is off while a read is in flight, except for that same repeat after a failed read. A denomination
  that went sold out or unlisted meanwhile is removed and the amount returns to $0. A Confirm tapped while the details are
  loading reads once more itself and places no new order unless that read succeeds; an unknown order may still be repeated. A kept form does not show a read as
  loading: it repeats its unknown order without waiting.
- **Confirm:** the existing Confirm sheet shows the card value, price, savings and Dash amount exactly as the screen
  did. Its Confirm places the order and pays it: [cardsrelay-purchase](../cardsrelay-purchase/README.md)
  (MO-1189).
- **Log:** one `DWLogger` line per load with the card id, card type, counts of listed / choosable / sold out / left
  out denominations (CardsRelay's listing, also for a card that cannot be ordered), the band count and the outcome. Never the email, session credentials, a refund address or
  CardsRelay's raw error text.
- **Change for CTX and PiggyCards:** percentages on the cost line and the Confirm sheet show up to 2 decimals with no
  trailing zeros (4.75% no longer reads 4.8%). Everything else on their Enter amount screen is unchanged.

## Acceptance criteria

- **AC-01, AC-02, AC-02b** Fixed cards: CardsRelay's denominations in order, sold out not addable, unusable ones left out.
- **AC-03, AC-04** Range cards: limits from the live details, inclusive.
- **AC-05 – AC-08** Savings per denomination and per band, premium wording, one price half a cent up, 2-decimal percentages.
- **AC-09** One card per order.
- **AC-10, AC-11** Loading, unavailable, sold out, could not load, unusable answer; re-reads keep Pay honest.
- **AC-12, AC-13** Confirm sheet matches the screen (it refused until MO-1189); balance check on the price.
- **AC-14** Buy routes through sign-in straight to Enter amount.
- **AC-15** One log line per load, no private data.
- **AC-16, AC-17** The kept entry only; CTX and PiggyCards unchanged apart from AC-08.

## Open

- Android (#1825) shows the higher saving at a shared band edge; iOS shows the lower.
- Whether CardsRelay rounds a half cent up or half to even in its quote: MO-1189's quote will show it.
- The release assumption: this stack reaches develop only together with MO-1191; without it a wallet user would pay and
  never see the card.

## Operational notes

- No database migration, no feature flag, no new endpoint: `CardsRelayAPI.merchant(id:)` (MO-1198) keeps its shape and now refuses an answer for another card.
- Rollback: revert the PR.
