# 0111 — Gate CardsRelay's Pay on a load state of its own and re-read it on every appearance

- **Status:** Proposed
- **Date:** 2026-12-20
- **Deciders:** romchornyi (ADR author)

## Context

On today's Enter amount screen a failed merchant load is written to the shared `error`, and
`DashSpendPayViewModel.checkAmountForErrors()` — called on every edit, cart change, network change and wallet event —
ends with `error = nil`. A refused or failed CardsRelay load would therefore be cleared by the next keystroke and Pay
would turn on over data CardsRelay never confirmed (devils-advocate finding, spec §1). Spec AC-10 also asks for a
fresh read on every appearance of the screen (opened, back from the background, back from the Confirm sheet) and when
the network returns after a failed read, with Pay off while a read is in flight. Today `.onAppear` →
`subscribeToUpdates` starts a read on appearance; the Confirm sheet's close reaches the view model through the
screen's `onDismiss` → `purchaseSheetDidDismiss()`, but that method also serves the purchase's wait for the sheet
to leave (and is called by its fallback timer in `waitForSheetDismissal`), so it starts no read; the return to the
foreground reaches nothing. Spec §8 left open whether the details are also read on a timer while the screen stays open.

## Decision drivers

- Spec §6 «Stale data never unblocks Pay»: 0 paths, unit test per trigger after each refusal and during or after a
  re-read.
- Spec AC-10, AC-11: loading shows nothing choosable; a re-read keeps a still-valid choice and drops a sold-out one.
- Spec §6 «No regression for CTX and PiggyCards»: their use of `error` stays as it is.
- AGENTS.md guardrail 3: unknown or failed data is modelled as such, never as a plausible default.

## Considered options

1. **A load state of its own** — the view model holds `loading(previous offer?)`, `loaded(offer)` or `failed(kind)`
   for CardsRelay, apart from `error`; Pay and `beginPurchase` require `loaded` with an orderable offer; each read
   carries a generation and only the latest generation's answer is applied, none after the screen is gone. Reads
   start on `subscribeToUpdates` (appearance), on `UIApplication.willEnterForegroundNotification` while subscribed,
   on a new view model call the screen's sheet `onDismiss` makes next to `purchaseSheetDidDismiss()` (the fallback
   timer keeps only resuming the wait), and on the network coming back while the state is `failed` (or while a read is in flight that then fails). No timer. A kept
   entry with no usable card id is `loaded(CardsRelayOffer.noCardId)` without a read (ADR-0110).
2. **Keep the load error in `error` and guard it** — `checkAmountForErrors()` leaves alone an error it does not own,
   in the way `canRecheck` already protects the funds verdicts; the same triggers start reads.
3. **Option 1 plus a 60-second timer** while the screen is open, to follow stock that changes about every minute.

## Decision outcome

**Chosen:** Option 1, with no timer. A state the wallet checks never write makes «only a successful read enables
Pay» true by construction, instead of relying on every present and future writer of `error` to respect an ownership
rule. One exception came with the purchase (owner, 2026-12-21, cardsrelay-purchase AC-09): a read that fails
once the Confirm sheet was opened, whatever closed it, gives a fourth state, `kept(offer)`. The form and the choice stay and Pay is off, except to repeat the
very card whose order at CardsRelay is unknown, while the last answer still offers its amount; that repeat places no new order, and its quote is checked before any Dash
is sent. Confirm asks again: when the repeat ran out, or a read failed while the sheet was open and there is no unknown order to repeat, nothing is ordered and a dialog says so. The form
stays through every failed read until one succeeds, and the network coming back reads again in this state too. A read under way does
not replace this state with `loading`, so the reason and the repeat stay available meanwhile. Whether the form is kept follows from
the sheet having been opened, never from what started the read; that
holds after Cancel too, where cardsrelay-amount showed the notice alone (owner, 2026-12-21). An answer without a form, «sold out» or «unavailable», is not kept: a read that
fails after it is an ordinary failed read. The owner closed spec §8's first question: re-read on every appearance and on network return only; a denomination
sold out while the screen stays open is refused by CardsRelay when MO-1189 creates the order.

One read is not a re-read of the screen: a Confirm tapped while the state is `loading` makes one itself, inside the
purchase, and places a new order only when it succeeds; an unknown order may still be repeated. It is the only read that runs while a purchase runs.

## Consequences

**Positive**
- No edit, cart change, network or balance event can enable Pay for CardsRelay; each is a unit test.
- A late answer from an older read cannot overwrite a newer one, and none lands after the screen is gone.
- CTX and PiggyCards keep their `error` handling untouched.

**Negative**
- Two sources now decide whether Pay is on for CardsRelay (the load state and the wallet checks' `error`); both
  content views and `beginPurchase` must read the one view model predicate that combines them.
- A foreground observer and a sheet-dismissal trigger are added to the view model's lifecycle.
- Stock may change while the screen stays open without being noticed until the next appearance (accepted, §11).

**Neutral**
- A timer can be added later on the same generation mechanism without changing the gate.

## Links

- Feature summary: [docs/features/cardsrelay-amount/README.md](../features/cardsrelay-amount/README.md) — AC-10, AC-11, §6 «Stale data never unblocks Pay», §8 (first question, closed here)
- Related: [ADR-0110](0110-turn-the-live-merchant-details-into-one-pure-cardsrelay-offer.md) (the state holds the offer)
