# 0099 — Sign out of CardsRelay through its own throwing call

- **Status:** Proposed
- **Date:** 2026-12-10
- **Deciders:** romchornyi (ADR author)

## Context

The merchant details sign out through `DashSpendRepository.logout()`, which is synchronous and cannot fail
(CTX and PiggyCards only delete Keychain keys). CardsRelay's sign-out can fail: the client's
`signOut(walletId:network:)` throws `.sessionStoreFailed` when the store could not end the record, and the
wallet user must then see the sign-out problem dialog with Log Out still offered (AC-11).

## Decision drivers

- Spec AC-11: a failed removal is reported as a temporary problem and can be repeated.
- Spec §6 «Other providers»: 0 behaviour changes in CTX and PiggyCards sign-in and sign-out.
- `.claude/rules/no-wildcard-match.md`: every `switch` over `GiftCardProvider` names each case.

## Considered options

1. **A CardsRelay-only throwing sign-out on its repository** — `DashSpendRepository` is unchanged;
   the merchant details view model's `logout(provider:)` names each provider: CTX and PiggyCards call their
   `logout()`, CardsRelay awaits it and shows the sign-out problem dialog when it throws.
2. **`logout() async throws` on the protocol for all providers** — CTX and PiggyCards wrap their body and
   never throw; every call site changes.
3. **A failure publisher** — `logout()` stays synchronous; the CardsRelay repository signs out in the
   background and publishes a failure the view model observes.

## Decision outcome

**Chosen:** Option 1. It leaves the live providers' code and call sites untouched and returns the failure
directly to the one place that shows the dialog. Option 2 changes two live providers for a need only
CardsRelay has. Option 3 delivers the error on a separate channel after the call returned, which is harder
to follow and to test.

Shape (PR review 2026-12-18): `signOutTarget()` reads the active wallet and network when the user taps Log Out, and
`signOut(from:)` signs out of that target, whatever is active by the time it runs. The merchant details call it
through `requestLogout(provider:)`; the repository's own `logout()` reads its target the same way, before its
task. No sign-out reads its target later.

The CardsRelay repository's protocol `logout()` runs the same sign-out and logs its outcome, so it is not a
no-op (AGENTS.md guardrail 3); the screens never call it for CardsRelay.

## Consequences

**Positive**
- CTX and PiggyCards unchanged (spec §6).
- The failure is a thrown error at the call site; one unit test covers it.

**Negative**
- One provider-specific arm in `logout(provider:)`.

**Neutral**
- If a later provider needs a failing sign-out, Option 2 becomes the natural generalisation.

## Links

- Feature summary: [docs/features/cardsrelay-login/README.md](../features/cardsrelay-login/README.md) — AC-11, §6
- Related: [ADR-0098](0098-retire-unremovable-sessions-in-a-list-outside-the-keychain.md)
