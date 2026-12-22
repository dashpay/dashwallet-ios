# CardsRelay sign-in: log in to the third DashSpend provider from a merchant's details

**Owner:** romchornyi · Introduced in the stacked PRs #1648–#1651 · Decisions [ADR-0096](../../adr/0096-extend-the-cardsrelay-client-with-check-session-and-context-bound-verification.md), [ADR-0097](../../adr/0097-keep-each-session-and-its-email-in-one-device-only-keychain-item.md), [ADR-0098](../../adr/0098-retire-unremovable-sessions-in-a-list-outside-the-keychain.md), [ADR-0099](../../adr/0099-sign-out-of-cardsrelay-through-its-own-throwing-call.md)

## Why

CardsRelay is becoming the third DashSpend gift-card provider, next to CTX and PiggyCards. Before a
wallet user can buy from it, they need a CardsRelay account on this device: sign in with an emailed
code, stay signed in across launches, and sign out. The API client for this
([cardsrelay-client](../cardsrelay-client/README.md)) already exists; this feature puts a screen
flow, a durable session and the session's lifecycle on top of it.

## What changed

- **Where:** on testnet and mainnet, on the details of a merchant whose explore data lists CardsRelay.
  Choosing CardsRelay opens the same DashSpend steps as CTX and PiggyCards: create an account or log
  in, then the email and the 6-digit code. CardsRelay sends no terms link yet, so the terms step
  ticks without one. On devnet a CardsRelay listing maps to no provider.
- **The code step:** a wrong code shows the tries left; an expired, used or 5-times-wrong code
  offers **Send a new code** (CardsRelay only). A rate limit keeps the step and the email and shows a
  live countdown before either action works again. An outage keeps the entry and shows the
  temporary-problem message. CTX and PiggyCards steps are unchanged.
- **Session:** one Keychain item per wallet and network, readable only while the device is
  unlocked, on this device only, holding the session and the signed-in email (ADR-0097). Switching
  wallets keeps each wallet's own session; switching the wallet or network while a code is pending
  cancels that sign-in, so a session never lands under another wallet (ADR-0096).
- **Checked on open:** opening a CardsRelay merchant checks the session online, as CTX does. A
  valid session stays; an expired credential is renewed. A renewal that never left the device, or
  that CardsRelay rate-limited, keeps the session and shows nothing. A renewal CardsRelay may have
  received (a 503, a dropped connection) is repeated at most once; the session ends when that is
  uncertain again or no repeat is allowed. An ended session, and a session CardsRelay ended, both
  show **Your session expired**, and Buy then asks to sign in again. Every case, including what a
  relaunch does, is in ADR-0094, "Renewal outcomes".
- **Sign-out:** **Log Out** on the merchant details, as for the other providers. If the session
  cannot be removed, a dialog says so, Log Out stays, and the session is never used again, also
  after a relaunch or a restore; removal is retried at every launch (ADR-0098, ADR-0099). Removing
  a wallet and a full wipe sign out of CardsRelay first.
- **Buy:** while CardsRelay is chosen, Buy opens the Enter amount screen ([cardsrelay-amount](../cardsrelay-amount/README.md)).
- **Changes for CTX and PiggyCards:** on a gift-card merchant, Buy now follows the chosen provider;
  the merchant's own deeplink opens only when no provider is chosen (before, the deeplink opened
  first). A gift-card merchant with no provider hides the provider block, and its Buy opens the
  deeplink or is disabled (before, it opened Pay with Dash). The «Your session expired»
  dialog is one shared helper for all three providers, and dialogs from the details are shown one
  at a time, only while the details are on top.
- **Logs:** each sign-in, new-code, check and sign-out step writes one `DWLogger` line with its
  outcome, so it reaches the exported log bundle. Never the email, the code or the session.

## Acceptance criteria

- **AC-01, AC-02** Sign in with email and code, back on the merchant details signed in as the
  masked email; an invalid email or a code that is not 6 digits sends nothing.
- **AC-03 – AC-07** Wrong code with tries left; a new code after an expired, used or 5-times-wrong
  code; a rate limit with CardsRelay's own wait; an outage keeps the entry.
- **AC-08 – AC-10** Signed in across relaunches; a temporary failure keeps the session, except in
  the cases listed in ADR-0094, "Renewal outcomes"; an ended session asks for sign-in.
- **AC-11 – AC-13, AC-17** Sign-out, also when removal fails; a session belongs to one wallet on one
  network and one email; a wallet or network switch during sign-in cancels it.
- **AC-14, AC-15** CardsRelay on testnet and mainnet, not on devnet; CTX and PiggyCards unchanged.
- **AC-16** Every step traceable in the exported log without personal data.

## Open with CardsRelay

- The explore `providerId` text is assumed to be `cardsrelay` (`TODO(cardsrelay-provider-id)`).
- Whether the access credential carries an expiry claim; without one every merchant open renews.
- Logo, terms link and support email (`TODO(cardsrelay-logo)`; no terms link or support email yet).

## Operational notes

- No database migration. New Keychain service `org.dash.cardsrelay.session`; four UserDefaults keys
  (`cardsRelaySession.v1.retiredRecordIds`, `.retiredAccountDigests`, `.installSwept`, `.installId`),
  kept through a full wipe on purpose.
- Rollback: revert the PRs. Stored CardsRelay sessions are then simply never read.
