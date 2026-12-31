# 0127 — Let only the SDK's refusal warn about an unfinished identity payment, and always offer to pay anyway

- **Status:** Proposed
- **Date:** 2026-12-29
- **Deciders:** llbartekll (ADR author)

Replaces one reading of [ADR-0040](0040-report-three-send-outcomes-and-retry-only-when-nothing-left-the-source.md): a Core
payment refused beside an unfinished asset lock is not in progress. The rest of ADR-0040 stands.

## Context

A registration or a top-up of an identity from Core pays in two steps: an asset lock on the Dash chain, then the credits
on Platform. When the second step does not happen, the money stays in the lock. Paying again then pays twice, because
the first lock can still go through.

The SDK now refuses such a second payment before it builds anything (`PlatformWalletError.unfinishedAssetLocks`, code
132). It asks Platform about the wallet's locks right before, and it names the ones that stand in the way. The user can
agree to pay beside them (`acknowledgeUnfinishedAssetLock`); the wallet forgets that agreement when it is loaded again.

The app read this refusal as "the payment may have been sent", because a refused top-up carries the class of the earlier
lock, lock held. Only Create username warned about an unfinished top-up, by a rule of its own over the stored lock rows,
and its "Continue anyway" now ends in the refusal, since nothing agreed to it. My Profile, Transfer and Send warned
about nothing.

## Decision drivers

- Funds safety: no second payment the user did not choose.
- A lock that cannot be finished must not block payments from Core for good.
- One rule for what counts as unfinished.

## Considered options

1. **The SDK's refusal opens one warning, with Finish and Pay anyway.** The refusal is recognised by its case.
2. **Keep the app's own check before the payment**, and let its button agree to the locks.
3. **Read the SDK's list of unfinished locks before the PIN prompt** and warn from it.
4. **Treat the refusal as an error with a sentence** that points to the transaction history.

## Decision outcome

**Chosen:** option 1.

- The refusal proves that this payment sent nothing. The app recognises it by its case, never by the class it carries:
  the lock a refused top-up names as held is an earlier one.
- Every place that pays for an identity from Core (Create username, the purchase of a listed name, My Profile, Transfer
  and Send) opens the same sheet, `UnfinishedLocksWarningSheet`. It shows the locks the refusal named, and no others.
- **Finish** goes through the wallet's own ways: `AssetLockRecoveryService` for a top-up, the registration coordinator
  for a registration, which then resumes the lock the user chose. It is offered only where a resume takes the lock
  further, and not while the app itself is paying with that lock.
- **Pay anyway** is always there, also after a Finish that failed. One tap agrees to every named lock and starts the
  refused payment again as a new one, with its PIN prompt. It stops, and pays nothing, when a lock the sheet showed as
  unfinished has been used since.
- Create username's own check is removed.

Option 2 keeps two rules that disagree: the app reads statuses from stored rows, the SDK also asks Platform. The SDK
also takes an agreement only for a lock a refusal has named. Option 3 does not know what refuses: the list holds locks
that stand in no payment's way. Option 4 leaves a user whose lock cannot be finished with no way to pay from Core.

## Consequences

**Positive**
- The user learns that nothing was sent, which earlier payment is in the way, and what can be done about it.
- The warning is the same in every flow and follows the SDK when its rule changes.

**Negative**
- The warning comes after the PIN prompt, because the refusal does.
- The agreement is lost when the wallet is loaded again (a relaunch, another wallet or network), so the next payment is
  refused again while the earlier lock is unfinished.
- A registration lock at another slot than the wallet's own, or one whose slot is taken, has no Finish.

**Neutral**
- There is no standing list of unfinished payments. The transaction details and Create username stay the places where
  one can be finished without a refusal.

## Links

- Code: `UnfinishedLocksRefusal`, `UnfinishedLocksAcknowledgement`, `UnfinishedLocksWarningViewModel`
- SDK: the refusal comes from [dashpay/platform](https://github.com/dashpay/platform), `packages/rs-platform-wallet/src/wallet/asset_lock/unfinished`
- Related ADRs: [0040](0040-report-three-send-outcomes-and-retry-only-when-nothing-left-the-source.md),
  [0092](0092-build-external-send-as-a-new-module-over-the-existing-spend-seams.md)
