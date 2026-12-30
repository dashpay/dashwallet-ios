# 0122 — Add an identity's missing keys in the background

- **Status:** Proposed
- **Date:** 2026-12-24
- **Deciders:** PastaPastaPasta (ADR author), on the product decision of 2026-12-24 in dashpay/dashwallet-ios#1812

## Context

Registration gives an identity a MASTER key, two authentication keys, a transfer key and the two
messaging keys. An identity made elsewhere, or by an earlier version, can lack some of them. A
`dashpay://sign` request then ends in "This wallet holds no key of your identity that may sign this
request", and a contact cannot write to the user. Until now only the messaging keys were added, and only
when the user did something that needs them.

## Decision drivers

- A request does not fail for a key the wallet could have made.
- The user is not asked about something they cannot judge.
- Nothing is spent from the Core balance, and nothing is paid twice for one key.

## Considered options

1. **Add missing keys in the background**, after a sync, without asking.
2. **Add the key when a request needs it**, with its own prompt. The request waits for a second
   transition to confirm, and can expire meanwhile.
3. **Say which key is missing** and offer a button. The user has to understand identity keys.

## Decision outcome

**Chosen:** option 1. After a sync, and when the active identity becomes known, the wallet reads that
identity from Platform and adds what is missing, at the ids after its last key, in one identity update
signed with the MASTER key.

- The CRITICAL authentication key and the transfer key count only when they are on, in this wallet, and
  without a contract bound, budget or expiry: nothing else may sign a request. A messaging key counts
  wherever it is held, since contacts find it on Platform.
- It runs only when the identity's credits cover the estimated cost (two messaging keys cost 0.0006 DASH
  on testnet), and takes its turn with the DashConnect writes, as each update names the next revision.
- A failed or unanswered try waits for the next sync, which reads the identity first, so a key that
  landed is not added again. An identity that lacks nothing is not read again until the app restarts.
  Three failed tries end it for that run of the app.
- It waits while a DashConnect request is open or may still open: the app built it on the identity as it
  is, and an update of the wallet's own would make it out of date. An approved `dashpay://sign` request
  counts as open until its result is known, also with its sheet closed, but for an hour after it was last
  sent at most: an app asks for no longer than that, and a request can stay without a result for good. This
  is checked again right before the update is sent. Giving way is no failed try; the next sync, or the
  closing of the sheet, looks again.
- Without the MASTER key in the wallet nothing can be added, and nothing is tried.

## Consequences

**Positive**
- A request finds its key, and contacts can write to an identity made elsewhere.

**Negative**
- The wallet spends a few credits without asking.
- The new keys are public on Platform, which shows that a wallet of this kind manages the identity.

**Neutral**
- The contact actions keep adding messaging keys themselves when they come first.

## Links

- Code: `DashWallet/Sources/Infrastructure/SwiftDashSDK/Identity/DWIdentityKeyMaintenance.swift`
- Issue: dashpay/dashwallet-ios#1812
