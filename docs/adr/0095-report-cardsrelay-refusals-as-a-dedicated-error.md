# 0095 — Report CardsRelay refusals as a dedicated error

- **Status:** Proposed
- **Date:** 2026-12-09
- **Deciders:** romchornyi (ADR author)

## Context

CardsRelay answers a refusal with a stable code, a message, the inputs concerned and, for some codes, `retryAfter` or `attemptsLeft`, plus limits or available stock on order refusals. The acceptance criteria require a distinct error kind for each documented code with those hints (AC-03, AC-04, AC-13, AC-17, AC-22), a class that says «sign in again», «temporary» or «wait», an unrecognised kind that keeps an unknown code, and «endpoint not found» kept apart from order and merchant not found. Four screen stories will `switch` over this type, and the repo's no-wildcard rule makes each of them name every case, so its shape is costly to change later.

## Decision drivers

- Every refusal reaches the screens intact; screens decide copy without reading CardsRelay's message text.
- AC-22: unknown codes still classed as «sign in again» or «temporary» when the answer says so.
- The team rule against wildcard arms over our own enums: a new case must fail to compile until someone decides its arm; adding cases to a shared enum forces every existing switch over it to change.
- Existing `DashSpendError` (`Services/DashSpend/DashSpendError.swift`) carries no hints for most cases (`invalidCode`, `invalidAmount`, `serverError`) and is switched on by CTX and PiggyCards code.

## Considered options

1. **A dedicated `CardsRelayError`** — one case per documented CardsRelay code with its hint payload, `unrecognised(code:)`, `endpointNotFound`, local kinds (not available on this network, invalid input, sign in again without a session), and a `kind` property every case answers: sign in again, temporary, wait, refusal.
2. **Extend the shared `DashSpendError`** — add the CardsRelay cases with payloads to the enum CTX and PiggyCards already use.

## Decision outcome

**Chosen:** Option 1. The CardsRelay cases need payloads that no other provider produces, and putting about fifteen of them into `DashSpendError` would force every existing switch over it to name cases CTX and PiggyCards never return, in a PR that is meant to change nothing they do. A dedicated type keeps the CardsRelay contract complete and the other providers untouched, and its `kind` gives screens one place to branch on the class.

## Consequences

**Positive**
- Screens get exact codes and hints and branch on `kind` for the common paths (sign in again, wait, retry).
- A screen handles `orderMayExist` before it reads `kind`: that case answers the `kind` of the failure it wraps (a lost connection reads «temporary»), yet the order may exist; `kind` then only explains the underlying failure. The same attempt can be sent again under its key. A new attempt is allowed too: nothing was paid for the possible first order, and it expires by itself in 30 minutes (cardsrelay-purchase, 2026-12-21).
- CTX and PiggyCards code is untouched; nothing outside the CardsRelay folder recompiles against new cases.
- A new CardsRelay code is added in one place and fails to compile in every screen that has not decided it.

**Negative**
- Code shared across providers that expects `DashSpendError` (for example a common error alert) needs a mapping from `CardsRelayError`; the screen stories write it.

**Neutral**
- If the providers' errors are ever unified, `CardsRelayError` can become one payload of a shared type without changing its cases.

## Links

- Feature summary: [docs/features/cardsrelay-client/README.md](../features/cardsrelay-client/README.md) — the acceptance criteria named above
- Related: [ADR-0094](0094-own-cardsrelay-session-renewal-in-one-actor-per-network.md)
