# 0096 — Extend the CardsRelay client with a session check and context-bound verification

- **Status:** Proposed
- **Date:** 2026-12-10
- **Deciders:** romchornyi (ADR author)

## Context

The spec asks the wallet to check the CardsRelay session online when a merchant listed by CardsRelay
opens, renewing it when its short-lived credential has expired and reporting a refused or ended session
with the «session expired» dialog (AC-08, AC-09, AC-10; clarify 2026-12-10). The MO-1198 client renews
only after CardsRelay refused a signed-in call (its sad §11 accepted debt: no proactive renewal), and no
signed-in call exists before MO-1187, so nothing can run that check today. A check that only reads the
store is ruled out by that clarify decision. Separately, the client pins the
active wallet and network when `verifyLoginCode` starts, so a wallet switch between asking for a code and
entering it would store the new session under the other wallet and replace its own session (AC-17).

## Decision drivers

- Spec AC-08/AC-09/AC-10 and the clarify decision «session checked online on merchant open, as CTX».
- Spec AC-17 and §6.1: a session belongs to one wallet on one network; no session is kept for either
  wallet when the wallet changes mid-sign-in.
- Spec §3: protocol rules (renewal, its one retry, refusal kinds) stay owned by the MO-1198 client.
- MO-1198 spec §7 KPI: client protocol changes the screen stories need — target 0.

## Considered options

1. **A new client call `checkSession()` plus an expected wallet and network on `verifyLoginCode`** —
   the client gains one call that reads the session and renews it through its own coordinator when the
   access credential has expired, and a verification that refuses locally when the active wallet or
   network is not the one the code was asked on.
2. **Probe with an existing signed-in call and check the context before and after verification** — call
   `order(paidByTransaction:)` with a fixed dummy transaction id on every merchant open («order not found»
   means alive), and compare the wallet before and after `verifyLoginCode`, signing out the session that
   landed on the wrong wallet.

## Decision outcome

**Chosen:** Option 1. It keeps every protocol rule inside the client (the renewal, its one retry, the
renewal-started mark, the refusal kinds) and gives the screens ready kinds to act on, at the price of two
small additions to the client. Option 2 sends a fake request to CardsRelay on every merchant open, spends
its rate limit and writes a misleading «order not found» line for the support engineer, and still leaves a
window in which a wallet's existing session is replaced.

The additions:

- `checkSession() async throws -> CardsRelaySessionState` (`.none` or `.active`): pins the call context
  like every call; on a network with no CardsRelay server (devnet) throws `.notAvailableOnNetwork`; loads the session
  through the coordinator (a renewal-started mark found on load ends it and throws `.renewalAbandoned`, as
  today); renews through the coordinator's existing renewal when the access credential has expired by its
  own expiry claim, read locally and not verified; renews on every check when the credential carries no
  readable expiry (as CTX refreshes on every merchant open). One log line, like every call.
- `verifyLoginCode(_:email:expecting:)`, where `expecting` is the `CardsRelaySessionKey` of the wallet and
  network the code was asked on: when the pinned context differs, it throws `.noSession` without
  contacting CardsRelay and without touching any session.
- `sendLoginCode(email:expecting:isStillCurrent:)` and `verifyLoginCode(_:email:expecting:isStillCurrent:)`
  also take `isStillCurrent`, the caller's own switch check: `false` before the request sends nothing, and
  after the answer `verifyLoginCode` keeps no pair.
- The coordinator gains `renewIfExpired(for:isValid:)`, which `checkSession()` uses: it loads the wallet's
  session and renews it through the same renewal as a refused call, with its one retry within 60 s, unless
  the caller's `isValid` (the credential's expiry read against the wall clock, as the coordinator's own
  clock is monotonic) says the access credential is still valid.

## Consequences

**Positive**
- The screens get `.signInAgain` / `.temporary` / `.wait` kinds and need no protocol knowledge.
- A wallet switch can never place a session under the wrong wallet or replace that wallet's session.
- One log line per check, in the client's existing format.

**Negative**
- MO-1198's KPI «0 client protocol changes in the screen stories» is missed on purpose, by two calls;
  #1620's reviewers see them in this stacked PR.
- Whether CardsRelay's access credential carries an expiry claim is not known yet; without one
  every merchant open renews, which adds renewals and so slightly more chances of a renewal cut off by the
  app closing (AC-10).

**Neutral**
- If #1620 is still open when this lands, the two calls can move into #1620 instead; the contract is the same.

## Links

- Feature summary: [docs/features/cardsrelay-login/README.md](../features/cardsrelay-login/README.md) — AC-08, AC-09, AC-10, AC-17
- Related: [ADR-0094](0094-own-cardsrelay-session-renewal-in-one-actor-per-network.md), the client this ADR extends
