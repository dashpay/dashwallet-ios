# 0093 — Ask for the PIN on the confirmation's Send, for the whole debit

- **Status:** Proposed
- **Date:** 2026-12-09
- **Deciders:** romchornyi (ADR author and author of the change), on the product owner's decision of 2026-12-09. Becomes Accepted only on a non-author Reviewer's approval of the PR that carries it (ADR-0001 rule 3).

## Context

Before the SwiftDashSDK migration the wallet asked for the PIN (or biometrics) after the user tapped Send on the confirmation. The refactor that introduced `WalletSendService` as the shared send boundary (April 2026, shipped in 9.0.0) moved the prompt for an address send into `prepareStandardSendForConfirmation`, ahead of building the transaction: it reused the order of the programmatic sends, which have no confirmation. The commit described a refactor, and no review discussed the new order. The DashPay contact payment later took the same order, and the review with its fee opened after a PIN already given.

So today the user is asked for the PIN before seeing the fee and the total, and the confirmation's Send only broadcasts. BIP70 requests and Internal Transfer still ask on the confirmation. The product owner asked to return to asking after the confirmation unless there was a specific reason. None was found: SwiftDashSDK signs without the PIN, so the prompt gates the spend (with the biometric spending limit), not the key.

## Decision drivers

- The user approves a spend after seeing what it costs: amount, fee and total.
- One order on every send route, so a user does not meet the prompt at different steps.
- The biometric spending limit counts what the send debits, fee included.
- Nothing leaves the wallet without the prompt; a refused prompt sends nothing and releases what the prepared send reserved.

## Considered options

1. **Prompt on the confirmation's Send** — prepare builds and signs without a prompt, the confirmation shows the fee, its Send asks for the PIN for amount plus fee, then broadcasts.
2. **Keep the prompt before the confirmation** (today's address and contact sends) — the confirmation only broadcasts, but the user authorizes before seeing the fee, and the order differs from BIP70 and Internal Transfer.
3. **Prompt both before and on the confirmation** — strictest, but asks twice for one payment.

## Decision outcome

**Chosen:** every send with a confirmation asks for the PIN or biometrics on the confirmation's Send, after the user saw amount, fee and total, for the whole debit, and broadcasts only after it (option 1). Preparing a send asks nothing. A send without a confirmation (programmatic sends, the swap deposit with a memo) builds first and then asks once, for amount plus fee, before broadcasting; a refused prompt drops the build. Checks that can change while the prompt is up (the contact, its payment channel, the restore sync, the network, the active wallet and identity) run again after it, before the broadcast. Option 2 is the order nobody chose; option 3 adds a prompt without protecting anything option 1 leaves open.

## Consequences

**Positive**
- The prompt is the user's approval of a spend they have just seen, on every route.
- The biometric spending limit counts the fee too.
- A cancelled prompt sends nothing and releases the prepared send.

**Negative**
- Building and signing run before the user authenticates, so anyone holding the unlocked app can see the fee of a send they cannot complete.
- The confirmation (address send) and the review (contact payment) close before the prompt appears, so a cancelled prompt returns to the amount step, where Continue / Send prepares the send again; the order of DashSync-era builds.

**Neutral**
- BIP70 and Internal Transfer already asked on the confirmation and do not change.
- The headless BIP70 payment (a payment request opened from another app, with no confirmation in this one) keeps asking before its build: it asks for the request's amount plus the estimated fee, and asks again if the build costs more. Moving it would change its own retry logic for no gain in what the user sees.
- The new Send flow (dashwallet-ios#1358 and the PRs below it) asks at Continue under its ADR-0039/0043 ("authenticate and prepare at Continue"); it adopts this decision when rebased on it.

## Links

- Related ADR: the new Send flow's ADR-0043 (dashwallet-ios#1406), whose Continue-time prompt this replaces.
- Product owner feedback of 2026-12-09 (QA round of the new Send flow).
