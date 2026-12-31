# 0103 — Spend from the wallet's own post-quantum Platform addresses before showing them

- **Status:** Proposed
- **Date:** 2026-12-18
- **Deciders:** llbartekll (ADR author)

## Context

From protocol 16 Platform credits only post-quantum addresses, so the wallet's own receiving address becomes a P2PQKH one
(`dash1q…`). The SDK keeps such addresses only for a manager told to store them, derives them from the mnemonic on
request, and spends them through separate calls. At the time of the decision it spent them in a transfer and in a
withdrawal to Core, not in a move to Shielded. An identity top-up and a registration paid from the Platform balance
select among both types too, but the SDK reports no fee for them before the call.

Credits can reach these addresses before the app shows one: the same seed may be used in another wallet.

## Decision drivers

- The app never shows or funds an own address it cannot spend from.
- Nothing changes for the user below protocol 16.
- An amount the app offers is one the SDK will accept.

## Considered options

1. **Spend first, show later.** Store, derive and spend the addresses in one change; show and fund them in a later one.
2. **One change for both.** Smaller total, but a receiving address would ship together with the first code that spends
   from it.
3. **Wait until the SDK spends them on every path.** No partial state, but credits that arrive from another wallet on
   the same seed stay invisible and unspendable in this app.

## Decision outcome

**Chosen:** option 1, with the move to Shielded left on classical addresses until the SDK spends post-quantum ones there.
The owner accepted that exception on 2026-12-18. It ended on 2026-12-23: the SDK now spends them there, and so does the
app.

- The manager stores own post-quantum addresses. The Platform address coordinator runs one SDK search for them each time
  it starts for a wallet (`PostQuantumAddressSearch`). The SDK derives the missing ones and repeats its balance pass until
  a pass finds no further address used. A failed search runs once more after a successful sync pass; if the balance may
  still be short, Home says so.
- The Platform balance counts both address types. A post-quantum address no proof has spoken for adds nothing.
- A transfer and a withdrawal to Core use the SDK calls that select among both types, from the account holding the most
  credits over both (`OwnPlatformFunds`).
- The fee and the largest amount of a transfer and of a withdrawal come from the SDK's preflight, which counts both
  address types. The confirmation shows that fee as a limit, and the spend passes it to the SDK, which selects its
  inputs again and refuses, before it signs, a spend that would keep more. The refusal names the new fee; the next
  confirmation shows it.
- An identity top-up and a registration use the SDK calls that select among both types, from the same account. The app
  offers amounts up to the balance less the fee headroom it already kept; the SDK decides the fee and refuses, before it
  signs, what the balance cannot pay.
- A move to Shielded, to the wallet's own pool or to someone else's, spends both types through the SDK calls that select
  among them. The largest amount comes from the SDK's preflight, which counts both and says how much one move can take.
  The confirmation shows the fee reserve of that preflight as a limit. The SDK's calls for this move take no limit, so
  the app asks the preflight again right before them and refuses when the reserve rose.
- Which type an own address shown or funded has follows the rule of
  [ADR-0102](0102-judge-a-platform-recipients-address-type-by-the-proved-protocol-version.md): the proved protocol
  version decides, and with the version unknown no own address is funded.
- Receive shows the classical address below protocol 16 and while the version is unknown: a network past 16 refuses a
  payment to it, so no credits move. From 16 it shows the post-quantum address and the classical one below it, marked
  as no longer credited.
- Funding from Core, a move from Shielded and a move from the identity credit the own address of the type the proved
  version names. So does the fallback address of a registration paid from Shielded.
- An identity top-up from Shielded is one SDK call that pays the identity from the pool, so it passes through no own
  address.

## Consequences

**Positive**
- Credits on own post-quantum addresses are counted and can be sent or withdrawn before the app ever shows such an
  address.

**Negative**
- An identity amount very close to the whole Platform balance can be offered by the app and refused by the SDK, because
  from protocol 16 the fee can exceed the headroom.
- Every amount typed for a transfer costs one proof query before Continue opens.
- Deriving the addresses reads the mnemonic from the keychain outside a user action.

**Neutral**
- Below protocol 16 the SDK selects classical addresses only, so the calls behave as the ones they replace.

## Links

- Related ADRs: [0102](0102-judge-a-platform-recipients-address-type-by-the-proved-protocol-version.md)
