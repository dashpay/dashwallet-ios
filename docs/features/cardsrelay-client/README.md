# CardsRelay client: one API client for the CardsRelay gift-card screens

**Owner:** romchornyi · Introduced in [#1620](https://github.com/dashpay/dashwallet-ios/pull/1620) · Decisions [ADR-0094](../../adr/0094-own-cardsrelay-session-renewal-in-one-actor-per-network.md), [ADR-0095](../../adr/0095-report-cardsrelay-refusals-as-a-dedicated-error.md)

## Why

CardsRelay is becoming the third DashSpend gift-card provider, next to CTX and PiggyCards. Four
screens will call it: sign-in, enter amount, payment and redemption details. Its rules are easy to
get wrong in each of them: a refresh credential presented a third time revokes the whole session
family on every device, a repeated order must not become two orders, and an outage must not sign
the user out while a retry is still possible. This client keeps those rules in one place, so the
screens build none of their own.

## What changed

- **Every call the app makes:** send a login code, verify it, renew the session, merchant
  details, place an order, read an order by id and by its paying transaction. The catalogue is not
  read here; the explore sync reads it.
- **Server by network:** testnet calls go to `https://api-staging1.cardsrelay.com`, mainnet calls
  to `https://api.cardsrelay.com`; both send `X-Client-Id: dcg_ios`. Devnet calls are refused
  locally. The servers are set in `CardsRelayConstants.baseURL(for:)`.
- **Session renewal in one actor per network** (ADR-0094): at most one renewal in flight per sign-in
  of a wallet, a temporarily failed renewal retried once within 60 s with the same credential (a
  renewal that never left the device, no connection or no host, is not counted), and the session
  ended locally rather than present a credential a third time. A session belongs to one wallet on
  one network. The client reads and writes it only through a `CardsRelaySessionStore` it is given
  (the sign-in screen supplies the secure store), and `signOut(walletId:network:)` ends it.
- **Orders:** every send of one purchase attempt carries the caller's `Idempotency-Key` and the same
  details. The merchant id, the amount, the attempt key and the refund address (an address of the
  call's network) are checked before anything is sent. An order CardsRelay is still processing is
  sent again after the wait it asks for (held to 1–10 s, at most 3 times). A send whose outcome is
  unknown (connection lost, unreadable answer, server error, unknown answer, idempotency conflict)
  is reported as "the order may exist". After a "still processing" answer so is every failure except
  a refusal of the order itself (sold out, a limit, refused and the like): CardsRelay returns an
  existing order for the same key, so such a refusal means that there is none. An order is sent only
  while the wallet and network its refund address belongs to are active.
- **Parsing:** every order state, reason, card kind, refund and multi-card field of CardsRelay's
  client API guide of 10 December 2026 is read. An unknown status or reason is kept as
  unrecognised and never fails the order; amounts keep CardsRelay's exact decimal text.
- **Errors as their own type** (ADR-0095): `CardsRelayError` has one case per documented code with
  its hints (wait time, tries left, limits, stock), and a `kind` that says sign in again,
  temporary, wait or refusal. Check `orderMayExist` before `kind`: it answers the wrapped failure's
  kind. While the order may exist, the same attempt can be sent again under its key; the purchase also
  allows a new attempt, because nothing was paid for the first order and it expires by itself in 30
  minutes. `DashSpendError` and the
  CTX and PiggyCards code are unchanged.
- **Logs:** one `DWLogger` line per call, so it reaches the exported log: the call, network,
  outcome, refusal code and message length. Never credentials, login codes, card secrets, email or
  refund address.

The orders are placed by [cardsrelay-purchase](../cardsrelay-purchase/README.md).

## Acceptance criteria

- **AC-01–AC-04** A login code is sent and verified; the session goes to the store for the active
  wallet on its network. A wrong, expired or over-tried code, malformed input and a rate limit each
  give their own error kind; the client never repeats a rate-limited call itself.
- **AC-05–AC-11b** One renewal per wallet on a network at a time, only after a refusal, with one
  retry within 60 s; a session ends only when CardsRelay ends it, when the retry also failed or
  its window was lost, or on sign-out. A session the store failed to save is kept for the app run;
  a store that cannot be read sends nothing and reports "temporary".
- **AC-12–AC-13** Merchant details, signed in or not: whether it can be ordered, its redeem type
  (unknown when not sent), fixed denominations with stock and savings, or a range with savings
  bands. An unknown merchant is "merchant not found"; a malformed id is refused locally.
- **AC-14–AC-17** An order returns what to pay, the expiry, the discount and the refund address;
  one purchase attempt yields at most one order; each order refusal has its own error kind.
- **AC-18–AC-21** Order reads return the status, reason, cards with their secrets, refunds and
  multi-card fields; unknown values never fail the order. Another account's order reads as not
  found. A lookup by payment transaction returns the same order.
- **AC-22** Every documented refusal code has an error kind; an unknown code keeps its code and its
  class.
- **AC-23–AC-25** Testnet goes to staging and mainnet to production, both with the iOS client id;
  devnet is refused locally; a
  call, its renewal and its repeat stay on the wallet and network where they started.
- **AC-26–AC-27** Every call has a line in the exported log, without secrets.
- **AC-28** Sign-out contacts nothing, stops every call and renewal in flight from using the
  session, and ends it in the store.

## Operational notes

- No migration, no feature flag, no setting. Rollback is a revert.
- The sign-in screen's session store must be keyed by wallet and network and keep a "renewal
  started" mark; the screen calls `signOut` on sign-out and on wallet wipe, for every network.
- A `signOut` that throws `sessionStoreFailed` ended the session for this app run only: the stored
  record may still be there and may be loaded again after a relaunch. The screen must not treat it
  as a completed sign-out or wipe cleanup; it shows the failure and calls `signOut` again for that
  wallet and network.
