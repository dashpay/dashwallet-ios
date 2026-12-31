# 0131 — Widen the contact destination to any username recipient

- **Status:** Proposed
- **Date:** 2026-12-22
- **Deciders:** Roman Chornyi (owner)

## Context

The send flow knows a username recipient only as a contact (`.dashPayContact`): the entry opens the pay choice only for an established contact, and the executor refuses anyone else before planning. Feature criterion AC-05 requires that a shielded payment is never refused because the person is not a contact.

## Decision drivers

- No refusal after Confirm for «not a contact».
- The feature widens the contact payment and adds no second payment flow.
- Every switch over the destination is exhaustive (project rule), so each new case multiplies arms.

## Considered options

1. **Widen the existing destination to a username recipient** that carries whether the person was a contact when the pay choice opened.
2. **Add a separate non-contact destination** beside the contact one and leave the contact path as it is.

## Decision outcome

**Chosen:** option 1. One path keeps one set of gates, outcomes and texts. The established-contact gate is removed for the shielded way. Whether the person was a contact is read once, when the pay choice opens, and decides only the Core way, «Pay via Core» on later refusals, and wording.

## Consequences

**Positive**
- A contact who stops being one after being picked needs no handover between two paths.
- The fresh read, the plan, the tip and the outcome table are reused unchanged.

**Negative**
- Replaces the rule that a contact payment checks the contact relationship at each step.
- Texts that say «contact» must be worded for any recipient.

**Neutral**
- A Core payment to a username still requires an established contact; that rule stays at the entry.

## Links

- Feature summary: [Pay any username](../features/shielded-username-payments/README.md)
- Related ADR: [0132](0132-give-username-payments-a-payer-scope-whose-identity-is-optional.md)
