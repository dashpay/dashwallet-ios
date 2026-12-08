# 0088 — Review and send the SDK's spend plan

- **Status:** Proposed
- **Date:** 2026-12-03
- **Deciders:** Roman Chornyi (owner), with Claude during the design pass. Becomes Accepted only on a non-author Reviewer's approval of the PR that carries it (ADR-0001 rule 3).

## Context

The transfer fee grows with the number of notes a transfer spends (0.0011414 DASH for one or two
notes, more for each further note; spec §1). The review must show the fee for the notes this
transfer spends (AC-06); the inline refusal must name the same missing amount the review would
(AC-08); Max must move what one transfer can carry minus its fee and name what stays (AC-07); and
after the review, a spent or vanished note or a changed fee must send nothing and show the review
again, while a note that arrived later does not count (AC-09). At the pin the SDK offers
`shieldedPlanSpend(walletId:account:kind:amount:)`, which returns the notes it would select and
their exact fee without reserving anything, and `shieldedTransfer(…account:…plan:)`, which runs
exactly that plan or throws `shieldedPlanChanged`.

## Decision drivers

- Exactness — §1 quality goal 2; spec §6 NFR: 100% of testnet transfers change both balances by exactly the amount and the transfer fee.
- AC-06, AC-07, AC-08, AC-09.
- `CLAUDE.md` guardrail 1: no copy of SDK logic in another layer; `prepare` never spends.

## Considered options

1. **Plan, then send the plan** — the form asks the SDK for a plan for the source account (account 0 or the identity's account) on every amount or Max; the refusal, the review and what stays after Max all read that plan; after the PIN or biometric check the app re-checks the scope (wallet, network, active identity) and sends `shieldedTransfer(account:plan:)`. A changed plan or a spent note sends nothing and shows the review again with a fresh plan.
2. **Estimate, then send without a plan** — the fee comes from `estimateShieldedFee(kind:numActions:)` over a note count the app works out, and the spend lets the SDK select notes at send time.

## Decision outcome

**Chosen:** option 1. The fee the user reviews is the fee of the notes that will be spent, because
the SDK spends exactly the reviewed plan; the refusal and the review cannot disagree, because they
read the same plan. Option 2 copies the SDK's note selection into the app and lets the SDK pick
different notes at send time, so the fee charged can differ from the fee shown (breaks AC-06 and
Exactness) and a note that arrived after the review can be spent (breaks AC-09).

## Consequences

**Positive**
- One source for the refusal, the review, Max and what stays; no fee arithmetic in the app beyond reading the plan.
- AC-09's «a note that arrived after the review does not count» holds by construction: the plan names its notes.
- The same path serves both directions; only the source account differs.

**Negative**
- A plan per amount change: the form waits for the SDK while the user types, and needs a stale-answer guard (an older plan must not overwrite a newer amount).
- A plan reserves nothing, so a spend from elsewhere between review and confirm forces a new review.

**Neutral**
- The existing shielded routes (to Core, to Platform) still estimate; moving them onto plans is outside this feature.

## Amendment (2026-12-04, re-review of fix round H1–H6)

- «One source for the refusal, the review, Max and what stays» now reads: the SDK. The plan decides
  the figures; whether free notes stay behind the one-transfer limit is the SDK's answer for one
  credit more than the sweep (H2); what stays after Max, an unmovable balance and an empty source are
  named from the source account's spendable credits in the SDK's local snapshot, read at plan time
  (notes a pending spend holds excluded; I2). The balance the form shows names none of them.

## Links

- Feature summary (acceptance criteria): [identity-shielded](../features/identity-shielded/README.md) AC-06, AC-07, AC-08, AC-09, AC-15
- Related ADR: [0087 — Add Identity Shielded as a transfer endpoint outside ChainNetwork](0087-add-identity-shielded-as-a-transfer-endpoint-outside-chainnetwork.md), [0089 — Take pending from the SDK's reserved spends](0089-take-pending-from-the-sdks-reserved-spends.md)
