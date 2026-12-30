# 0129 — Pay a private contact from Shielded alone, at the address their latest request gave

- **Status:** Proposed
- **Date:** 2026-12-29
- **Deciders:** llbartekll (ADR author)

## Context

A contact whose latest request came through a key exchange gives a Shielded address and no Core one.
[ADR-0126](0126-send-contact-requests-by-the-sdks-route-and-pay-private-ones-from-shielded.md) left them without a Pay
button.

The address is in the wallet's own state, not on a screen anyone can check. The contact can replace it with a new
request at any time. The wallet learns of that only when it reads the requests, and a payment to the old address still
goes through: the network does not know that it was replaced.

The SDK holds the notes of a payment whose result is not known. It does not refuse another payment to the same address
while other notes cover it, so a second try can pay twice.

## Decision drivers

- A payment to a private contact links the two people nowhere in public.
- Nobody is paid at an address they have replaced, as far as the wallet can know.
- Nobody is paid twice for one payment
  ([ADR-0040](0040-report-three-send-outcomes-and-retry-only-when-nothing-left-the-source.md)).
- What the wallet does not know is not given as an answer about the contact.

## Considered options

1. **The contact is a recipient of Send, paid from Shielded only, with the address checked until the spend starts.**
   Costs a read of the network at the tap, and a payment that waits for the one before it.
2. **Offer every balance, as for a pasted Shielded address.** More people could pay, but a payment from Core or Platform
   puts the payer and the amount on a public chain, which is what the contact chose to avoid.
3. **Read the address once, when Send opens.** Simpler, but Send can stay open for long, and the contact may replace the
   address meanwhile.
4. **Let a second payment go while the first one is not settled.** Faster for two payments in a row, but the wallet
   cannot tell a new payment from a second try of the same one.

## Decision outcome

**Chosen:** option 1.

- "Pay privately" in the contact's profile, and the contact's row in the list of Send, open Send with the contact as the
  fixed recipient and Shielded as the fixed source. No other source is offered, whatever its balance.
- The address is the one of the latest request, also when an earlier request of the other kind gave another. A latest
  request without an address gives none.
- The tap reads the requests first. Send opens only after that read ended with everything read and left an address. A
  read that failed or left requests unread offers to try again and says nothing about the contact.
- The address and the state of the read are checked at Continue, before the PIN and after it. An address other than the
  one Send opened with refuses the payment. So does an earlier spend from Shielded that has not settled, to whomever it
  went, and one the wallet cannot tell about.
- An earlier spend counts as unsettled while the wallet's own record of it is pending, or while the SDK holds credits
  for it. The SDK broadcasts a spend also when its pending record could not be stored, so the record alone would miss
  that one. The held credits are not known until the first balance read of a launch, so they alone would miss others.
- Such a refusal sent nothing and offers no Retry: the payment is opened anew from the contact, which reads the address
  again. When an earlier spend is the reason, the text says that it may be the same payment and points to History. It
  never says to try again.
- The fee and the total are those of the SDK's plan
  ([ADR-0104](0104-price-a-spend-from-the-shielded-pool-with-its-plan-before-the-confirmation.md)).
- An amount up to the fee of one transfer is sent, with a warning: the contact cannot use it alone.
- The profile lists the payments sent to the address the contact gives now. The wallet does not keep whose address an
  earlier one was. So the profile of a private contact never says that there are no payments, and always says where the
  payments to an earlier address are.
- While payments can be missing from the list, the profile says why: they are still being read, a read failed (with Try
  again), or one came to an address of an older request and no request says whose it was.

## Consequences

- A person without a Shielded balance cannot pay a private contact.
- Only one private payment can be under way at a time.
- An address replaced after the last read is not noticed, and the payment goes to the old one. The contact still
  receives it, because every address they give belongs to the same Shielded account.
- A payment sent before the contact replaced their address is in Home's history and no longer in their profile.

## Links

- [ADR-0040](0040-report-three-send-outcomes-and-retry-only-when-nothing-left-the-source.md)
- [ADR-0104](0104-price-a-spend-from-the-shielded-pool-with-its-plan-before-the-confirmation.md)
- [ADR-0126](0126-send-contact-requests-by-the-sdks-route-and-pay-private-ones-from-shielded.md)
