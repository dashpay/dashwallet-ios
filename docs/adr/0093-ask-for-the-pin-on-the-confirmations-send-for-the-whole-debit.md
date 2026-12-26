# 0093 — Ask for the PIN on the confirmation's Send, for the whole debit

- **Status:** Accepted
- **Date:** 2026-12-09
- **Deciders:** romchornyi (ADR author and author of the change), on the product owner's decision of 2026-12-09. Becomes Accepted only on a non-author Reviewer's approval of the PR that carries it (ADR-0001 rule 3).

## Context

Before the SwiftDashSDK migration the wallet asked for the PIN (or biometrics) after the user tapped Send on the confirmation. The refactor that introduced `WalletSendService` as the shared send boundary (April 2026, shipped in 9.0.0) moved the prompt for an address send into `prepareStandardSendForConfirmation`, ahead of building the transaction: it reused the order of the programmatic sends, which have no confirmation. The commit described a refactor, and no review discussed the new order. The DashPay contact payment later took the same order, and the review with its fee opened after a PIN already given.

So today the user is asked for the PIN before seeing the fee and the total, and the confirmation's Send only broadcasts. BIP70 requests and Internal Transfer still ask on the confirmation. The product owner asked to return to asking after the confirmation unless there was a specific reason. None was found: SwiftDashSDK signs without the PIN, so the prompt gates the spend (with the biometric spending limit), not the key.

## Decision drivers

- The user approves a spend after seeing what it costs: amount, fee and total.
- One order on every send route, so a user does not meet the prompt at different steps.
- The biometric spending limit counts what the send debits, fee included.
- On the sends this decision covers, nothing leaves the wallet without the prompt; a refused prompt sends nothing and releases what the prepared send reserved.

## Considered options

1. **Prompt on the confirmation's Send** — prepare builds and signs without a prompt, the confirmation shows the fee, its Send asks for the PIN for amount plus fee, then broadcasts.
2. **Keep the prompt before the confirmation** (today's address and contact sends) — the confirmation only broadcasts, but the user authorizes before seeing the fee, and the order differs from BIP70 and Internal Transfer.
3. **Prompt both before and on the confirmation** — strictest, but asks twice for one payment.

## Decision outcome

**Chosen:** the address send and the DashPay contact payment ask for the PIN or biometrics on the confirmation's Send, after the user saw amount, fee and total, for the whole debit, and broadcast only after it (option 1). Preparing them asks nothing. The programmatic Core sends without a confirmation (`WalletSendService.send`, the swap deposit with a memo) build first and then ask once, for amount plus fee, before broadcasting; a refused prompt drops the build. A check that needs no prompt and can already refuse the send runs before the prompt, so a send that cannot go out neither asks nor uses up the biometric allowance. Checks that can change while the confirmation or the prompt is up run again after it, before the broadcast: for every Core send above (`PreparedStandardSend`), the selected and the running network, the host's wallet instance and the active wallet are still the ones it was signed with, checked in the same main-actor operation that submits it; the contact payment checks its wallet, network and DashPay identity again after the prompt, together with the contact, its payment channel, the restore sync and the connection, but these checks and the SDK's submit are separate steps, not one operation. BIP70 requests and Internal Transfer keep their own prompt rules (Neutral, below). Option 2 is the order nobody chose; option 3 adds a prompt without protecting anything option 1 leaves open.

## Consequences

**Positive**
- The prompt is the user's approval of a spend they have just seen, on every route.
- The biometric spending limit counts the fee too.
- A cancelled prompt sends nothing and releases the prepared send.

**Negative**
- Building and signing run before the user authenticates, so anyone holding the unlocked app, or scanning a payment request on the lock screen, can see the fee of a send they cannot complete; the build also reserves its inputs until the send is dropped. On the lock screen a failed build shows a fixed message instead of the build's error, which can carry wallet figures.
- The confirmation (address send) and the review (contact payment) close before the prompt appears, so a cancelled prompt returns to the amount step, where Continue / Send prepares the send again; the order of DashSync-era builds.

**Neutral**
- An interactive BIP70 request asks on the confirmation, as before, under its own rule (`BIP70InteractivePolicy.requiresAuthentication`): a signed request in an unlocked session with spending confirmation turned off goes out without a new prompt; an unsigned request, or one made on the lock screen or before the session's first PIN, always asks, for amount plus the estimated fee. Unchanged here.
- Internal Transfer asks on its confirmation, as before, and passes no spend amount to the prompt, so the biometric spending limit does not count it. Unchanged here; tracked in dashwallet-ios#1381.
- The headless BIP70 payment, the in-app CTX gift-card purchase (`SendCoinsService.payWithDashUrl`, with no confirmation of its own), keeps asking before its build: it asks for the request's amount plus the estimated fee, and asks again if the build costs more. Moving it would change its own retry logic for no gain in what the user sees. Its fee estimate is tracked in dashwallet-ios#1531 and #1532. The BIP70 sends (interactive and headless) and the masternode unban do not yet run the signer check before their broadcast: dashwallet-ios#1624.
- The new Send flow (dashwallet-ios#1358 and the PRs below it) follows this decision: Continue prepares without a prompt and Confirm's Send asks, for the whole debit (an identity's credits at their DASH value).

## New Send

Confirm's Send runs every refusal that needs no PIN before its prompt, on every route, through one check (`ExternalSendExecutor.preflight`): the wallet, network or Current identity changed; the plan's own checks (offline, the send slot, the signer, a payment request's expiry); an amount below the minimum; offline on every routed send; on the Core asset-lock routes the send slot, a removal reloading the wallet and the input limit; a Platform to Core or Identity Max no longer confirmed; Continue's pricing again, with its balance and funding checks and refusing a fee above the confirmed one (a Core to Identity miner fee excepted, dashwallet-ios#1856; on every route but Core to Core, whose built transaction holds both, a Shielded source, and the Core to Shielded Max drain); and the seam's own reads, made by the same readers the send uses (Platform to Shielded's shield capacity, a Shielded Max's sweep re-plan, the Core to Shielded Max drain's preview). Its reads are bounded by 30 seconds. While it runs Confirm is in a checking state: Send busy, Cancel hidden, the sheet cannot be swiped away; a close of the flow meanwhile ends it with no prompt and no outcome. A refusal is the send's outcome, with its one "External send outcome:" line. The send runs the same check again after the prompt, so a change made while the prompt was up is refused then, after the PIN. Some refusals can still come only after the prompt, because the SDK decides them inside the spend: Platform to Shielded's live capacity at the shield call, a Shielded sweep under the SDK's note lock, an asset lock's build refusals (the fee rose, the inputs), and the drain's own match of its preview at build time. Some could be asked before the prompt and are not yet (dashwallet-ios#1857): the SDK wallet not being open, the drain's sync and pending-marker checks, and a typed Shielded amount's notes changed or waiting on an earlier spend since Continue.

## Links

- Related ADR: the new Send flow's ADR-0043 (dashwallet-ios#1406), whose Continue-time prompt this replaces.
- Product owner feedback of 2026-12-09 (QA round of the new Send flow).
