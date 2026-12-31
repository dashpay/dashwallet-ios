# Pay any username

**Owner:** romchornyi · MO-1238

## Why

A shielded payment to a username was possible only between established contacts, from a payer who
had a username of their own. The payment itself needs neither: the recipient publishes a shielded
address on their DashPay profile, and it can be paid from the wallet's Shielded balance.

## What changed

- **Send to username searches everyone.** Matching contacts come first, other users below them,
  from three typed characters on.
- **A person who is not a contact gets the same pay choice**, with Shielded only. Whether they can be
  paid is read before an amount is entered.
- **A wallet without a username can pay a username** from its Shielded balance.
- **Pay is offered on the screens that show a non-contact** (Add contact, a contact request's
  profile) and on a contact whose Core channel is broken.
- **History names whom each payment paid**, from a record written under the spend plan's nullifiers
  ([ADR-0130](../../adr/0130-record-each-username-payment-under-its-spend-plans-nullifiers.md)).
  A row a sync rebuilt names nobody.

## Behaviour worth knowing

- There is no extra caution on a first payment to a stranger. The username is shown in full in the
  search results, on the pay choice and on Confirm.
- The text typed in Send to username goes to Platform from three characters on. It is never logged.
- Confirm asks for one more tap when the username's address or owner changed since the last payment
  from the same source, or when an earlier payment may already have been paid.
- The payment records are kept in the app's preferences, so they are in device backups. They are
  removed with the wallet.

## Not in scope

- Core payments to a non-contact.
- A Shielded way in the Send flow's address field.
- Listing payments received from a non-contact.

## Dependencies

`.platform-ref` needs dashpay/platform#8110 (the spend plan exposes its nullifiers).

## Decision log

[0130](../../adr/0130-record-each-username-payment-under-its-spend-plans-nullifiers.md),
[0131](../../adr/0131-widen-the-contact-destination-to-any-username-recipient.md),
[0132](../../adr/0132-give-username-payments-a-payer-scope-whose-identity-is-optional.md).
