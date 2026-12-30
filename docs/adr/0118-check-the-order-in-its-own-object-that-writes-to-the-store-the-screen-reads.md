# 0118 — Check the order in its own object that writes to the store the screen reads

- **Status:** Proposed
- **Date:** 2026-12-21
- **Deciders:** romchornyi (ADR author)

## Context

The card screen's view model polls CTX and PiggyCards with one timer and has about 900 lines. CardsRelay's checking has its own rules: two paces, a wait CardsRelay asks for, one wallet and network, a session, a stop on a card or a refunded state, and a refund to label.

## Decision drivers

- AC-06, AC-07 and the spec §6 paces, provable with a controlled clock.
- AC-18: nothing is asked or written under another wallet or network.
- AC-21: CTX and PiggyCards polling unchanged.
- One file, one responsibility (`CLAUDE.md` guardrail 4).

## Considered options

1. **A `CardsRelayOrderWatch` object**, one per open card screen, with an injected client, store, wallet context and clock. It writes what it learns to the store; the view model builds the screen from the store and the watch's live condition.
2. **More branches in `GiftCardDetailsViewModel`'s ticker.**

## Decision outcome

**Chosen:** option 1. The watch is started when the card view appears and the app is active, and stopped otherwise. It checks at once on start, then every 2 s up to the slow point and every 15 s after it, never sooner than CardsRelay asked: a wait still running is kept in the app's memory beyond the screen and also delays the first check. It makes no check for a stored card or for a refunded order whose refund payment is labelled by its transaction id; while the label is by fit it asks until one answer comes, once per opening. A switch of wallet or network pauses it; a wipe of its wallet stops it. It captures the wallet and network at the start of each check and drops an answer that arrives under another. Facts that must outlive the screen go to the store; what is only true now (sign in, another account, the last failure) stays in memory and is never written over a stored state.

## Consequences

**Positive**
- Every pace and stop rule is testable without a screen.
- The screen has one source for a card and a state, online and offline.
- The CTX and PiggyCards ticker is not edited.

**Negative**
- Two polling mechanisms live in one screen.
- One more type and a boundary to keep: the watch shows nothing, the view model decides no check.

**Neutral**
- A later background check could reuse the watch; this feature does none.

## Links

- Spec: [spec.md](../spec.md)
- SAD: [sad.md](../sad.md) §4
- Related: [ADR-0117](0117-keep-what-cardsrelay-answered-in-its-own-table-keyed-by-the-payment-txid.md); ADR-0113 of the repository's log

## Amendment 2026-12-21 — asking and committing

Self-review found the same defects around a check that is stopped while it works. A check now has two phases. **Asking** (store reads, gates, the wait, the request) can be stopped and writes and publishes nothing; only a wait CardsRelay asked for is kept, up to 5 minutes. **Committing** (keeping the answer, naming the refund payment) is never stopped, runs one at a time, and a later check waits for it. One state says whether a refunded answer is kept and what is still to be named; with it kept, CardsRelay is not asked again while the card screen lives, and a naming that could not finish is tried again at the pace with no request. A check already stopped starts no commit.
