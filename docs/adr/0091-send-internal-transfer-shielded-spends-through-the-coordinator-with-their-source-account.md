# 0091 — Send Internal Transfer shielded spends through the coordinator with their source account

- **Status:** Proposed
- **Date:** 2026-12-03
- **Deciders:** Roman Chornyi (owner), with Claude during the design pass. Becomes Accepted only on a non-author Reviewer's approval of the PR that carries it (ADR-0001 rule 3).

## Context

Internal Transfer's shielded spends run through `ShieldedTransferCoordinator`
(`UI/Payments/InternalTransfer/Shielded/`): it authorizes the user, re-checks the wallet and the
network at confirm (`revalidate`, `executionRefusal`), refuses a second run while one is in flight
(`beginTransfer`) and calls the SDK. It spends from shielded account 0 only, hardcoded in its row
filters (`:472`, `:486`), SDK calls (`:1449`, `:1552`, `:1883`) and shield recipient (`:2041`).
Two other spends of account 0 call the SDK directly: the identity top-up from the profile
(`SDKIdentityProfileSheet.swift:757`) and the identity creation from the pool
(`DWIdentityRegistrationCoordinator.swift:3104`). The new route spends from account 0 (to Identity Shielded) or from the
identity's account (back), and must keep every rule of a spend: the PIN or biometric gate (AC-15),
the scope re-check that now includes the active identity (AC-09, spec §6.1), and at most one send
per confirmation (AC-10).

## Decision drivers

- No double send — §1 quality goal 1; spec §6.1 abuse cases (stale review, second confirmation).
- `CLAUDE.md` guardrail 1: never copy-then-adapt the auth gate or its trampolines; every spend goes through the app's send boundaries.
- fix-review-findings «prefer one choke point»: a guard added in one entry point and bypassed by another (platform#5860) is the defect class to avoid.

## Considered options

1. **Extend the coordinator** — the coordinator takes the source account as a parameter instead of account 0 and gains a «send this plan» operation (ADR-0088); its auth gate, scope re-check (wallet, network, and now the active identity for this route) and one-in-flight rule cover the new route unchanged.
2. **A separate executor** — a new identity-shielded executor that reuses `AuthenticationGate` but has its own scope re-check and in-flight guard; the coordinator stays untouched.

## Decision outcome

**Chosen:** option 1. For every Internal Transfer spend and every spend from or into Identity
Shielded, the rules that keep money safe stay in one choke point, and a rule added later is added
once. Option 2 shares the auth gate but copies the scope re-check and the in-flight guard, so the
two would drift — the copy-then-adapt shape guardrail 1 was written after. The two direct spends of
account 0 above are outside this feature and stay as they are; no SDK call with the identity's
account may sit outside the coordinator, the store (ADR-0086) and History's ownership query (ADR-0090).

## Consequences

**Positive**
- One place to test the at-most-once and stale-review rules; each route then needs only a test that it goes through it.
- Removing the hardcoded account 0 makes the coordinator ready for roadmap step 4 (paying a contact from either shielded balance).

**Negative**
- The change touches code that serves the existing shielded routes; the existing routes need tests that they still spend from account 0.

**Neutral**
- The coordinator's current filters that read account 0 for its own bookkeeping take the route's account instead; their meaning does not change for the existing routes.

## Amendment (2026-12-03, review)

The Identity Shielded review sends through `InternalTransferRunner.shared`, which owns the one
coordinator every Internal Transfer route uses. The runner refuses a review while a route transfer
runs or waits for its PIN, and holds that door while the review is checked and sent, so one transfer
runs at a time across routes. A coordinator made per review would have kept the busy guard to that
one review. Other shielded spends outside Internal Transfer (Send, CoinJoin move, recovery, unban,
the profile's unshield) still use their own coordinators; they are outside this feature. Recorded
by review 2026-12-03 (F6).

## Amendment (2026-12-04, full review)

- The planner (ADR-0088) calls the SDK's spend plan with the identity's account too: a plan
  reserves nothing and sends nothing, so it joins the coordinator, the store and History's
  ownership query as the places that may call the SDK with that account (G11 d).

## Amendment (2026-12-05, pasta-precheck)

- The amount-based routes (withdraw, unshield, transfer by amount, sweep or not) and the sweep /
  spend-ceiling read keep the explicit source account, but in the live app they spend Shielded
  (account 0) only. `ShieldedSpendSDK.spendsByAmount(from:)` answers which accounts a route may
  spend; the live SDK answers `account == 0`.
- A nonzero source account is refused at one choke point in the coordinator, right after the
  spend environment resolves and before any availability read, address read, authorization or
  spend: the route fails with `unsupportedSourceAccount` and nothing is sent.
- The static `sweepAvailability` answers `.unavailable` for a nonzero account (and the spend
  ceiling `nil`); it never traps. This replaces the `precondition(account == 0)` recorded by
  review 2026-12-03 (F14).
- Identity Shielded is spent only through `sendReviewedPlan` (ADR-0088). Per-account availability
  for the amount-based routes is roadmap step 4.

## Links

- Feature summary (acceptance criteria): [identity-shielded](../features/identity-shielded/README.md) AC-09, AC-10, AC-15, AC-16
- Related ADR: [0088 — Review and send the SDK's spend plan](0088-review-and-send-the-sdk-spend-plan.md), [0089 — Take pending from the SDK's reserved spends](0089-take-pending-from-the-sdks-reserved-spends.md)
