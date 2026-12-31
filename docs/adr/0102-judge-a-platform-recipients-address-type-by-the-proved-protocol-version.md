# 0102 — Judge a Platform recipient's address type by the proved protocol version

- **Status:** Proposed
- **Date:** 2026-12-16
- **Deciders:** llbartekll (ADR author)

## Context

Platform protocol 16 adds post-quantum addresses (P2PQKH, `dash1q…`, and P2PQSH, `dash1m…`) and stops crediting the
classical ones (P2PKH, `dash1k…`, and P2SH, `dash1s…`). Below 16 it is the other way round. Testnet and mainnet reach 16
at different times, and one build of the app runs on both, before and after. The app must not send to an address the
network would refuse, and must say why.

The SDK reports two versions. The verified one comes from a proved answer of the network and is absent until there is
one. The effective one starts at a built-in value and never says that it is only a start.

## Decision drivers

- An unknown version is shown as unknown, not as an old network.
- No app release is needed when a network reaches 16.
- A payment that works today keeps working when the version cannot be read.

## Considered options

1. **Judge by the verified version, read while the app runs.** One rule, `PlatformRecipientPolicy`, for every payment to
   someone else's Platform address.
2. **Judge by the effective version, or by one kept on the device.** Always has an answer, but a wrong one on a network
   not read yet.
3. **Send and let the network refuse.** No rule in the app, but the refusal comes after the PIN, and for a Shielded
   payment after the proof.

## Decision outcome

**Chosen:** option 1.

| Verified version | Post-quantum recipient | Classical recipient |
|---|---|---|
| below 16 | refused: not supported yet | sent |
| 16 or later | sent | refused: no longer accepted |
| unknown | refused: cannot be checked yet | sent |

- The refusal is shown on the address, before the amount, and is checked again before and after the PIN.
- The version comes from `WalletProtocolCompatibilityController`, which belongs to one running network and is empty after
  a network switch. It is not stored.

## Consequences

**Positive**
- A network that reaches 16 needs no app release for this.
- A new way to pay an outside Platform address asks the same rule.

**Negative**
- A post-quantum address cannot be paid until the network has answered once.
- With the version unknown on a network past 16, a classical recipient is refused by the network and not by the app. No
  credits move. A payment from the Platform balance reports the refusal (consensus code 10830). A Shielded payment has
  built its proof by then and reads as unconfirmed, because the SDK takes no refusal after a broadcast as final; its notes
  stay reserved until the SDK releases them.

**Neutral**
- Payments to the wallet's own Platform address are not judged by this rule.

## Links

- Related ADRs: [0053](0053-open-dashconnect-on-mainnet-and-gate-each-request-by-protocol-14.md),
  [0065](0065-recognize-platform-refusals-by-consensus-code-in-one-table.md)
