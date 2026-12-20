# 0103 — Spend from the wallet's own post-quantum Platform addresses before showing them

- **Status:** Proposed
- **Date:** 2026-12-18
- **Deciders:** llbartekll (ADR author)

## Context

From protocol 16 Platform credits only post-quantum addresses, so the wallet's own receiving address becomes a P2PQKH one
(`dash1q…`). The SDK keeps such addresses only for a manager told to store them, derives them from the mnemonic on
request, and spends them through separate calls. It spends them in a transfer and in a withdrawal to Core. It does not
spend them in a move to Shielded, an identity top-up or a registration paid from the Platform balance, and it reports no
fee for a transfer before the transfer is made.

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
The owner accepted that exception on 2026-12-18.

- The manager stores own post-quantum addresses. The Platform address coordinator derives the missing ones after it
  starts and after each successful sync pass.
- The Platform balance counts both address types. A post-quantum address no proof has spoken for adds nothing.
- A transfer and a withdrawal to Core use the SDK calls that select among both types, from the account holding the most
  credits over both (`OwnPlatformFunds`).
- A transfer that may spend post-quantum addresses has a fee not known beforehand: the wallet holds credits there, or
  the network is proved at protocol 16 or later (or at no version), where a payment can land there before the signing.
  The confirmation then names no fee figure, Max is not offered for a transfer, and the SDK refuses, before it signs, an
  amount its own reserve leaves no room for. A confirmation that did name the classical figure is refused at execution
  once this holds.
- A move to Shielded, an identity top-up and a registration keep spending classical addresses. Where one of them falls
  short, the message names the amount that sits on post-quantum addresses and what can be done with it.
- Which type an own address shown or funded has follows the rule of
  [ADR-0102](0102-judge-a-platform-recipients-address-type-by-the-proved-protocol-version.md): the proved protocol
  version decides, and with the version unknown no own address is funded.
- Receive shows the classical address below protocol 16 and while the version is unknown: a network past 16 refuses a
  payment to it, so no credits move. From 16 it shows the post-quantum address and the classical one below it, marked
  as no longer credited.
- Funding from Core, a move from Shielded and a move from the identity credit the own address of the type the proved
  version names. An identity top-up from Shielded passes through an own address and then spends it, so from protocol 16
  it stops with a message before anything is sent.

## Consequences

**Positive**
- Credits on own post-quantum addresses are counted and can be sent or withdrawn before the app ever shows such an
  address.

**Negative**
- Such credits cannot be moved to Shielded or pay for an identity until the SDK supports it.
- Without Max, a transfer of the whole balance takes a try: the SDK's refusal is the only source of the limit.
- Deriving the addresses reads the mnemonic from the keychain outside a user action.

**Neutral**
- Below protocol 16 the SDK selects classical addresses only, so the calls behave as the ones they replace.

## Links

- Related ADRs: [0102](0102-judge-a-platform-recipients-address-type-by-the-proved-protocol-version.md)
