# 0126 — Send contact requests by the SDK's route and pay for private ones from Shielded, only after the user agrees

- **Status:** Proposed
- **Date:** 2026-12-28
- **Deciders:** llbartekll (ADR author)

Supersedes [ADR-0124](0124-read-key-exchange-contact-requests-before-every-classical-one.md).

## Context

From protocol 16 DashPay has two kinds of contact request. The classical one is the `contactRequest` document, paid from
the identity's credits. The other goes through a key exchange (`privateContactRequestV2`): nothing on chain links the
two people, and the wallet pays for it from its Shielded notes. An identity registered at protocol 16 has no classical
DashPay keys until its owner adds them, so for many people the second kind is the only one that reaches them.

ADR-0124 sent the classical kind only and refused the other. It said that sending the other kind would supersede it.

The SDK names the kind for each pair (`contactRequestRoute`). It answers only after the wallet has read, in this process,
the requests that came through key exchanges; before that it throws `privateContactStoreNotRead` (code 74). Its DashPay
sync does not read them. A send through a key exchange takes a minute or two, has no parameter for a fee or a limit, and
has no price of its own. Once a transition has left the phone, its result can stay unknown.

## Decision drivers

- Nothing is paid from Shielded that the user was not asked about.
- Nobody pays twice for one request.
- The user learns the kind and the cost before the PIN prompt.
- Which kind reaches a contact is one rule, and the SDK has it.

## Considered options

1. **The SDK's route decides; the user agrees to a paid request on the preview sheet, with an estimate.** Costs a read
   of the network when the sheet opens and another one after the PIN.
2. **The user chooses the kind.** The choice means nothing to most people, and for most pairs only one answer works.
3. **Pay without asking, as for the classical kind.** Fewer taps, but it spends a balance the user keeps apart, without
   showing the cost.
4. **Keep the classical kind only (ADR-0124).** Nobody who has not enabled DashPay at protocol 16 can be asked.

## Decision outcome

**Chosen:** option 1.

- `SwiftDashSDKContactsService.previewContactRequest(to:)` reads the requests, asks for the route and gives the sheet one
  step: a classical request, a private one, keys the own identity lacks first, or nobody to reach. Below protocol 16 the
  read answers `protocolVersionNotActive`; the contact's own keys then decide, as before.
- The estimate, marked "~" (ADR-0104), adds up the SDK's prices of the two documents a first request writes and takes off
  once what both hold for the payment itself. Without a price the sheet shows none, and still says beside the button that
  the Shielded balance pays. A pool known to hold fewer than 250 notes, or a known balance below the estimate, ends at
  the sheet. What the app does not know refuses nothing: the SDK or a node decides.
- After the PIN the app reads and asks for the route again. A step other than the one the user agreed to sends nothing
  and adds no key. The identity's own classical keys are added only on the classical way.
- The answer that accepts a request takes the same way. One that costs nothing from Shielded goes out after the PIN, as
  before; any other opens the sheet first, on every screen that offers Accept. The SDK does not say whether an answer was
  paid for or found among those sent before, so no text claims that a fee was taken.
- An action that showed no step, such as the request to the person who sent an invitation, never pays: it leads to the
  sheet instead.
- One action per pair runs at a time, in a task of the contacts service, and goes on when its screen is closed. How it
  ended is told only to the identity it went out from, also when the user has switched to another wallet meanwhile.
- Only a request that was certainly not sent is offered again (ADR-0040). For one with an unknown result the contact is
  marked and gets no button until the SDK releases its hold on the pair, also after a restart.
- The requests that came through key exchanges are read in the background too: with each refresh by the user, every five
  minutes while the app runs, and every minute while Contacts is open.
- The Keychain item of the wallet's key exchanges stays as ADR-0124 describes it.

## Consequences

- People who have not enabled DashPay at protocol 16 can be asked.
- The fee the network takes can differ from the estimate: it grows with the number of notes spent, and the estimate
  counts two. Nothing holds it to the estimate until the SDK takes a limit.
- The contract id and the type name of key exchanges are written down in the app, because the Swift SDK does not expose
  them.
- A contact whose latest request came through a key exchange cannot be paid from this app yet: such a contact gives a
  Shielded address and no Core one. The app says so instead of offering Pay.

## Links

- https://github.com/dashpay/platform/pull/7788
- https://github.com/dashpay/dashwallet-ios/pull/1900
- [ADR-0040](0040-report-three-send-outcomes-and-retry-only-when-nothing-left-the-source.md)
- [ADR-0104](0104-price-a-spend-from-the-shielded-pool-with-its-plan-before-the-confirmation.md)
