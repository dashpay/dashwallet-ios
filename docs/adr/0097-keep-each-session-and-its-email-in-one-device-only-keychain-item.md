# 0097 — Keep each CardsRelay session and its email in one device-only Keychain item

- **Status:** Proposed
- **Date:** 2026-12-10
- **Deciders:** romchornyi (ADR author)

## Context

MO-1198 left the durable session store to this story: the `CardsRelaySessionStore` protocol keys every
operation by wallet and network and carries the renewal-started mark, but only an in-memory store exists.
The spec adds the signed-in email, kept with the session and dropped with it (AC-01, AC-10, AC-11, AC-13),
in the device's secure storage, readable only while unlocked, on this device only, and under its own wallet
and network (spec §6 «Storage protection», §6.1). The protocol's `save(pair)` carries no email.

## Decision drivers

- Spec §6 «Storage protection»: 100% of sessions and emails in secure storage, unlocked-only, this device
  only, per wallet and network.
- Spec AC-10, AC-11, AC-13: an ended or signed-out session takes its email with it; only the new email's
  session remains.
- MO-1198 store contract: one record per wallet and network, writes applied in order, a failed read is not
  «no record».

## Considered options

1. **One Keychain item per wallet and network holding the pair, the mark, the email and a record id** —
   generic-password item, protection `WhenUnlockedThisDeviceOnly`, not synchronizable; the email is staged in
   memory when the code is asked for and written with the next `save` of that key.
2. **Two items per wallet and network: the session and the email** — the email item written by the sign-in
   screen after verification.

## Decision outcome

**Chosen:** Option 1. A single item is written and deleted in one Keychain operation, so the session and
its email can never part (an ended session cannot leave its email behind, and a renewal cannot lose it).
Option 2 can leave an email without a session, or a session without its email, whenever one of the two
writes fails. Reusing `KeychainService`
(global keys, no protection attribute) is not an option: spec §6 rules it out.

Shape: service `org.dash.cardsrelay.session`, account `<network>:<walletIdHex>`, value a JSON object
`{recordId, accessToken, refreshToken, renewalStarted, email, installId}` with a random `recordId` per sign-in (used by
ADR-0098). A `save` over the key's live item is a renewal: it keeps the item's record id and email, even
while an email is staged. Only a `save` with no live item for the key (none, retired or undecodable) takes the
staged email, as a new item with a new record id; the staged email is then used up (PR review 2026-12-18:
a renewal saved while an unverified sign-in had staged its email took that email). The store answers the email through `signInState(for:)`
(`.signedIn(email:)`).

## Consequences

**Positive**
- Meets spec §6 storage protection with the protection setting `PinStore` already uses.
- Sign-out, end and wipe each remove one item.

**Negative**
- The store has two calls outside the MO-1198 protocol (stage an email, read the sign-in state); only the
  CardsRelay repository uses them.
- A sign-in whose save failed is no sign-in: the client holds nothing, and the code is spent. The code screen
  says signing in did not finish on this device, closes that code's step and offers only a new code until one was sent; a code
  CardsRelay accepted with an answer the app cannot read is treated the same way (clarification, re-review
  2026-12-11 and PR review 2026-12-18, within this feature; the decision is unchanged). A renewal whose save failed still keeps the renewed pair for the rest of
  the run: the stored item keeps its renewal mark, so the screen and the client agree, and the next launch ends
  that session. Dropping the adopted pair is the coordinator's side of this rule; it comes with the session step
  of the feature (dashpay/dashwallet-ios#1649), not with the store.

**Neutral**
- Moving the email into the protocol later is a local change in the store and the client.

## Links

- Feature summary: [docs/features/cardsrelay-login/README.md](../features/cardsrelay-login/README.md) — AC-01, AC-10, AC-11, AC-13, §6, §6.1
- Related: [ADR-0098](0098-retire-unremovable-sessions-in-a-list-outside-the-keychain.md)
