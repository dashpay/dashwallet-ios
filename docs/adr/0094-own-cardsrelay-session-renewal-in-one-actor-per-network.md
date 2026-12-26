# 0094 — Own CardsRelay session renewal in one actor per network

- **Status:** Proposed
- **Date:** 2026-12-09
- **Deciders:** romchornyi (ADR author)

## Context

CardsRelay rotates the refresh credential on every renewal and treats a credential presented a third time, or a second time more than 60 seconds after the first, as reuse: it revokes the whole token family and signs out every device holding one. The four screen stories make signed-in calls concurrently, from different screens, while the access credential can expire at any moment. AC-05 to AC-11 fix the rules: one renewal per wallet on a network at a time, a renewal only after a refusal, one retry within 60 seconds after a temporary failure, a renewal-started mark kept through the session store, an in-memory pair when the store fails to save a renewal, and sessions kept per wallet and network. This ADR decides where those rules live.

## Decision drivers

- The main quality goal: never revoke the token family; never sign out on an outage while the one retry remains (AC-07, AC-08).
- The non-functional targets: ≤ 1 renewal and ≤ 1 repeat per signed-in call; ≤ 20 s of idle time per renewal send (an idle timeout between packets, not a deadline for the whole send; the separate 60 s retry window is checked by the coordinator).
- AC-06: at most one renewal per sign-in of a wallet on a network across the whole app run (amended in review, 2026-12-10: each wallet's session is its own token family; and 2026-12-11: a replaced sign-in's renewal may still await its answer, which is discarded), whichever screen made the call; a call refused for a credential already replaced is repeated without renewing.
- AC-25: a CardsRelay session belongs to one wallet on one network.
- The session store is built by the sign-in story, so the rules must sit behind a narrow seam it can implement.
- An existing building block: `TokenRefreshActor` already joins concurrent callers to one in-flight refresh for CTX, PiggyCards and Coinbase.

## Considered options

1. **A dedicated session coordinator actor per network** — `CardsRelaySessionCoordinator` holds the current pair and a generation number per wallet, runs at most one renewal per sign-in of a wallet, counts each refresh credential's presentations and its 60-second window across renewals, sets and clears the renewal-started mark, keeps an in-memory pair when a renewal's save fails (a sign-in whose save fails keeps none, ADR-0098), and talks to an injected `CardsRelaySessionStore` keyed by wallet and network.
2. **A CTX-style token service on the shared `TokenRefreshActor`** — a `CardsRelayTokenService` singleton like `CTXSpendTokenService`, with the new rules added around the shared actor and in the API's refusal handling.

## Decision outcome

**Chosen:** Option 1. The renewal rules are one state machine (current generation, presentations, window, mark), and an actor that owns all of it is the only place where AC-06's «credential already replaced» check and AC-07's «at most twice» count can be enforced without races. The shared `TokenRefreshActor` joins callers but knows nothing about generations, presentation counts, the 60-second window or wallets, so option 2 would split these rules between the actor, the token service and the API, the shape in which the CTX client today ends the session on any failed renewal.

The coordinators exist once per network for the app run, because AC-06 counts each wallet's renewals across every screen. Per AGENTS.md guardrail 4 they are not a bare `static let shared`: a small registry keyed by network creates them, the API receives it by injection, and tests build their own registry with a fake session store and clock.

## Renewal outcomes

What the coordinator does with each outcome of a renewal (`CardsRelaySessionCoordinator.renew` and
`settleFailedRenewal`). A *presentation* is a send of the refresh credential whose outcome is unknown.
The budget is per held refresh credential, so it counts across renewals and screens; a successful renewal
starts a new one.

| Outcome | Counts as a presentation | Session | The user sees |
|---|---|---|---|
| A new pair | no (a new budget starts) | kept; a failed save keeps the pair in memory for this run | nothing |
| 401 of any code or with no readable body, or `AUTH_INVALID` on any status but 429: the credential is refused | no | ends at once | **Your session expired** |
| The request never left the device (no connection, no host) | no | kept; the mark is cleared (see below) | nothing |
| The renewal-started mark could not be written, so nothing is sent | no | kept | nothing |
| The session store cannot be read, or the network is not supported: nothing is sent | no | kept | nothing |
| 429 of any code or with no readable body, `RATE_LIMITED` on any status but 401, or an invalid-input refusal: refused before CardsRelay looked at the credential | no | kept; the mark is cleared (see below) | nothing |
| An unfinished renewal mark found when the credential is next loaded | no | ends, nothing is sent | **Your session expired** when the merchant details check loads it first; nothing when a signed-in call does (see below) |
| Anything else: a 503, a dropped connection after the send, an unreadable answer on another status, any other refusal | yes, one | repeated at once while fewer than two are counted and the first was sent at most 60 seconds ago; otherwise the session ends | nothing while it is repeated; **Your session expired** when it ends |

The last row is what this ADR's Context calls a temporary failure: the coordinator cannot tell whether
CardsRelay spent the credential, so every answer that is not one of the rows above it is treated as
possibly spent.

- **The 60 seconds** run from the send of the first presentation. The window is checked when a presentation
  fails and again before the first send of every renewal, so a later check that finds it expired ends the
  session without sending.
- **A mark left in the store** ends the session when that credential is next loaded, which is the first check
  or call for the wallet after a relaunch (the coordinator reads the mark as an unfinished renewal). Nothing
  happens at launch itself. When the merchant details check is the first to load it, they show
  **Your session expired**; when a signed-in call loads it first, that call fails with the session ended and
  the next check shows nothing. The mark stays when
  the app is killed during a sent renewal, when the store fails to clear it, when an earlier presentation of the credential had an unknown
  outcome and the renewal that followed was refused or never sent, and when the store's record may hold
  another pair than the held one (a failed save). "Cleared" in the table means none of these applies.
- **A renewal that is superseded** (its wallet's session is ended or replaced while it runs, for example
  by a sign-out) ends nothing itself. A wallet or network switch does not supersede it: the renewal runs
  on for its own wallet and network, and only a not-yet-sent check is cancelled by the repository's
  context check. When the user taps Log Out on the merchant details during the check, the details do not show
  **Your session expired** even for an ended session.

## Consequences

**Positive**
- All token-family rules live in one type and are unit-tested in isolation with a fake store, a stubbed network and an injected clock.
- The `CardsRelaySessionStore` protocol is the whole contract MO-1196 implements: load, save, mark renewal started, clear the mark, end, each keyed by wallet and network.
- A wallet or network switch cannot mix sessions: the call's context picks the coordinator and the store key.

**Negative**
- It does not look like the CTX and PiggyCards token services, so a reader familiar with them has a new type to learn.
- One more process-wide object (the registry), justified here and in its type doc.

**Neutral**
- `TokenRefreshActor` stays as it is for the other providers; nothing shared changes.
- Moving to option 2 later would mean re-spreading the rules, roughly 2–3 days with tests.

## Links

- Feature summary: [docs/features/cardsrelay-client/README.md](../features/cardsrelay-client/README.md) — the acceptance criteria named above
- Related: [ADR-0095](0095-report-cardsrelay-refusals-as-a-dedicated-error.md)
