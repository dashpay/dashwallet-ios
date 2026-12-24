# 0087 — Measure returned funds as the fallback address increase

- **Status:** Proposed
- **Date:** 2026-11-09
- **Deciders:** romchornyi (ADR author and author of the change)

## Context

After a charged Shielded registration failure ([ADR-0086](0086-classify-a-charged-shielded-registration-failure-by-the-sdks-proven-outcome.md)) the wallet must state exactly how much came back to the Platform Payment balance. The network does not tell the client: the penalty is a flat 10 000 000 credits plus the Shielded verification fee (100 000 000 plus 22 000 000 per action) plus the processing fee metered so far, and DAPI drops `gas_used` and the address balance changes from the result it forwards. The app itself names the address that receives the remainder — the lowest-indexed Platform Payment address, or from protocol 16 the next post-quantum receiving address ([ADR-0103](0103-spend-from-own-post-quantum-platform-addresses-before-showing-them.md)), passed as `sendToAddressOnCreationFailure` — and Platform address sync reports that address's balance.

## Decision drivers

- The stated amount is the amount that reached the Platform Payment balance; where the network gives no figure, the increase on the address that received it, rounded down to the duff.
- Until the funds are seen, no amount and no advice to try again; the amount, once stated, never changes.
- The SDK proves only that the create's inputs are spent and its identity was not created, not where the money went (ADR-0035).

## Considered options

1. **Increase on the fallback address over a snapshot taken just before sending** — the coordinator syncs the Platform addresses, reads the address's balance before the Type-20 call and keeps it with the failure; the first synced increase that can be the return (the denomination minus a penalty between 132 000 000 and 500 000 000 credits) becomes the returned amount.
2. **Exit denomination minus an estimated penalty** — stated at once, without waiting for sync.

## Decision outcome

**Chosen:** the returned amount is the first synced increase of the fallback address over a snapshot read after a Platform address sync just before the Type-20 call, taken only when it lies between the denomination minus the largest and the smallest penalty (option 1). The smallest penalty is the protocol's floor for one action (10 000 000 + 100 000 000 + 22 000 000 credits); the largest, 500 000 000, covers six actions and the metered processing fee. If the sync fails, the snapshot is unknown and no amount is stated for that attempt. It states what actually arrived, so the balance on Home rises by exactly the stated amount. Option 2 would state a figure that differs from the balance, because the penalty depends on metered fees.

## Consequences

**Positive**
- The stated amount matches the balance the wallet holder sees.
- "Checking where the money went" maps directly onto "not seen yet".

**Negative**
- A payment from elsewhere that reaches the same address before the return is synced is counted in when the total still lies in the return's range (at most 0.00368 DASH wide), and the figure is then wrong for good: it never changes once stated. A spend from that address synced together with the return is netted the same way: if the net increase still lies in the range, it is stated, understated by the spend, for good. Any net change outside the range, from a payment or a spend, leaves the checking message in place unless a later sync shows a qualifying increase.
- The explanation waits for Platform address sync; if a qualifying increase is never seen, or the sync before sending failed, the checking message stays.
- A penalty above the bound (a processing fee far beyond today's) would leave the checking message instead of an amount.
- The registration waits for one Platform address sync before the create is sent.

**Neutral**
- Zero, or an increase outside the return's range, is not taken as a returned amount.
- If DAPI later forwards the charged fee, the figure can come from the network and the snapshot can go.

## Links

- Feature summary: [docs/features/shielded-registration-failure/README.md](../features/shielded-registration-failure/README.md)
- Related ADR: [0086 — Classify a charged Shielded registration failure by the SDK's proven outcome](0086-classify-a-charged-shielded-registration-failure-by-the-sdks-proven-outcome.md)
- Issue: #1265.
