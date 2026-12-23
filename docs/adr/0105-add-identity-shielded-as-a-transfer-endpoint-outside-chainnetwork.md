# 0105 — Add Identity Shielded as a transfer endpoint outside ChainNetwork

- **Status:** Proposed
- **Date:** 2026-12-03
- **Deciders:** Roman Chornyi (owner), with Claude during the design pass. Becomes Accepted only on a non-author Reviewer's approval of the PR that carries it (ADR-0001 rule 3).

## Context

Internal Transfer has to offer Identity Shielded as a source and a destination for the pair
Shielded ↔ Identity Shielded (US-02, US-03, AC-14). Its endpoints are `TransferSource` and
`TransferDestination` (`InternalTransferViewModel.swift:46–63`), which wrap `.balance(ChainNetwork)`
and already carry `.identity` (the identity's credits) outside `ChainNetwork`; the type's own
documentation says `ChainNetwork` and `InternalTransferRoute` never learn about the identity.
`ChainNetwork` (core, platform, shielded) is shared by Home's balance rows, the Send toggle and
Receive. Spec §8 asked whether adding Identity Shielded to Internal Transfer agrees with ADR-0064,
which models Receive options as a Receive-only enum so that Identity never becomes a `ChainNetwork`
case.

## Decision drivers

- Identity Shielded has no Home row and stays off Send and Receive (spec §3 non-goals); its amount counts in Home's total only (amendment below).
- ADR-0064: Identity is not a chain; a type's name matches its behaviour (`CLAUDE.md` guardrail 7).
- No wildcard arms over the app's own enums: a new case must fail to compile until each `switch` decides it (`.claude/rules/no-wildcard-match.md`).

## Considered options

1. **A new endpoint case** — `.identityShielded` on `TransferSource` and `TransferDestination`, next to `.identity`, and a route for the Shielded ↔ Identity Shielded pair; `ChainNetwork` is unchanged.
2. **A new `ChainNetwork` case** — `.identityShielded` in `ChainNetwork`, reached through `ChainNetwork.allCases` and `InternalTransferRoute` like the other balances.

## Decision outcome

**Chosen:** option 1. It keeps Identity Shielded out of Home, Send and Receive by construction,
and it follows the shape Internal Transfer already uses for the identity's credits, so ADR-0064
holds unchanged and spec §8's question closes with «it agrees». Option 2 contradicts ADR-0064
and makes every one of `ChainNetwork`'s users exclude the new case by hand, Home's balance rows
first, which would break spec §3.

## Consequences

**Positive**
- `ChainNetwork` and its users do not change; ADR-0064 needs no successor.
- The compiler lists every Internal Transfer `switch` over the endpoints that has to decide `.identityShielded`.
- The Simple / Advanced offering rules of AC-14 attach to the endpoint, separate from `availableNetworks`.

**Negative**
- Internal Transfer gains a third non-chain endpoint and a route that is not an `InternalTransferRoute` case; validation, Max and execution need a branch for it in a 2700-line ViewModel.

**Neutral**
- Later routes to or from Identity Shielded (Core, Platform) are spec §3 non-goals; they would add routes for the same endpoint, not a new endpoint.

## Amendment (2026-12-19): Home's total adds Identity Shielded

The product owner asked that money paid to the user's username counts in the Home balance (spec AC-18).
Home's total adds the active identity's Identity Shielded through `HomeBalancePresentation`, which reads the
identity store's state and the one published hold read. Home still has no Identity Shielded row and
`ChainNetwork` is unchanged, so the decision above holds; only the driver's «off the Home total» no longer does.

## Links

- Feature summary (acceptance criteria): [identity-shielded](../features/identity-shielded/README.md) AC-04, AC-14
- Related ADR: [0106 — Review and send the SDK's spend plan](0106-review-and-send-the-sdk-spend-plan.md); [0064 — Model Receive options as a Receive-only enum](0064-model-receive-options-as-a-receive-only-enum.md)
