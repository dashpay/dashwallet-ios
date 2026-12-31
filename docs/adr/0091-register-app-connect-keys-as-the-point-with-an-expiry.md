# 0091 — Register App Connect session keys and fences as ECDSA_SECP256K1 with an expiry

- **Status:** Proposed
- **Date:** 2026-12-09
- **Deciders:** Bartosz Rozwarski
- Changes the key shape named in
  [ADR-0015](0015-fence-a-pending-sign-in-on-disconnect.md) and
  [ADR-0075](0075-turn-off-unattributed-dashpay-profile-keys-except-keys-that-cannot-be-checked.md);
  their decisions stand.

## Context

The wallet registered every App Connect session key, and every fence, as ECDSA_HASH160: the
identity held the hash160 of the public key.

From protocol version 16 Platform adds no ECDSA_HASH160 key in an identity update (rs-dpp
`validate_identity_public_keys_structure` v2, `may_be_added`; consensus error 10541). With the old
shape no approval and no disconnect of a pending sign-in would land once that version activates.
It adds an ECDSA_SECP256K1 key at every security level, with or without an expiry.

When this was decided, protocol version 16 was not final and asked for more: it added an
ECDSA_SECP256K1 authentication key only with an expiry at most 14 days after the time of the block
that adds it, and with a total budget of at most 10 Dash (dashpay/platform#7252). Since
dashpay/platform#8061 it holds only a temporary classical key to those two bounds
(`max_temporary_classical_key_lifetime_ms`, consensus error 40223, a charged refusal;
`max_temporary_classical_key_budget`, consensus error 10542), and that is an ECDSA_P384 key above
MEDIUM with an expiry. The wallet registers no such key.

The wallet gave a session key up to 365 days, and 90 days by default
([ADR-0009](0009-answer-app-connect-request-v2-with-wallet-derived-keys-under-wallet-limits.md),
which says its caps can be lowered by a later decision).

The App Connect DIP (dashpay/dips#181) says a wallet SHOULD register session keys as
ECDSA_SECP256K1 and MAY register them as ECDSA_HASH160, and that apps MUST accept both: an app
finds each key on the identity by its point or by the hash160 of its point. The response carries
private keys only, with no key type or id.

## Decision drivers

- Approvals and disconnects keep working on protocol versions 14, 15 and 16 with one shape, so
  nothing depends on which version the network runs.
- Apps that follow the DIP need no change.
- Connections made before this change keep working, and can be listed and disconnected.

## Considered options

1. **Register the point, with an expiry, on every version.**
2. **Choose the type by the protocol version read at runtime.**
3. **Move to a post-quantum key type.**

## Decision outcome

**Chosen:** option 1.

- **Session keys.** A new session key is ECDSA_SECP256K1 holding the 33-byte compressed point,
  with the bound, budget and expiry of its grant (`AppConnect.authIntendedKey`). Every grant
  already has an expiry (ADR-0009).
- **The cap is wallet policy.** Platform does not ask for the expiry, the lifetime or the budget
  of a session key. The wallet keeps all three: they limit what a key that leaks from an app can do.
- **Lifetime and budget.** (The wallet reads the two bounds of a temporary classical key from the
  SDK when it checks a request, `AppConnect.TemporaryKeyBounds`, and holds session keys to them: the
  numbers here are what protocol version 16 answers today, and the 14 days are the wallet's cap
  where the network has no such bound.) A
  session key lives at most 14 days, and gets 14 days when the app asks for no expiry. An app's
  longer ask is cut to 14 days, and the approval sheet offers 3, 7 and 14 days or a date within 14
  days. The expiry is counted from a proved block time, which the block that adds the key is never
  earlier than, so an expiry at the cap is within the bound. Every session key has a
  budget, out of a connection limit of at most 5 Dash (ADR-0009, unchanged), which is within the
  10 Dash bound. The same lifetime holds on protocol versions 14 and 15, so nothing is chosen by
  network version here either.
- **Fences.** A new fence is ECDSA_SECP256K1 holding the point, HIGH, budget 1, with an expiry
  7 days after the block time proved with the identity read it is planned from
  (`AppConnect.fenceKey`, `fenceExpiry`). A key holds its id after it expires, so the fence still
  closes the window for good. When the read carries no block time the device's clock stands in, so
  the pending sign-in can still be fenced. The 7 days are the wallet's own fixed choice, half of
  the 14 days, which leaves a clock that is off the same room either way.
- **Keys from before.** Intents keep the type and data they recorded, so earlier keys stay
  ECDSA_HASH160. Wherever the wallet asks "is this key this derived key" it accepts either form
  (`AppConnect.DerivedPublicKey.isKey`): the answered-before check, the check before signing, and
  the wallet's own fences. `AppConnect.isAppConnectAuthKey` accepts both types.

Option 2 adds a runtime choice that buys nothing, since the chosen shape is valid on every version
the wallet supports. Option 3 is a separate piece of work: apps and the DIP do not handle those
types yet.

## Consequences

**Positive**
- App Connect works after protocol version 16 activates.
- Registering a key costs less (the DIP measured 17.0 M against 19.6 M credits on a version 14
  devnet), and each signature slightly less.

**Negative**
- A connection lasts at most 14 days. After that its keys no longer sign, the wallet lists it as
  Expired, and the app has to ask for a new sign-in, though Platform would take a longer expiry on
  every version.
- A request is not checked, and can be tried again, when the bounds cannot be read. A fence keeps a
  fixed 7 days, so a disconnect does not wait on that read.
- ECDSA_SECP256K1 keys are unique across Platform and never free their hash. ECDSA_HASH160 keys
  could be shared across identities, though one identity could not register the same hash twice,
  even under different key ids.
- An ECDSA_SECP256K1 key cannot be added while its hash160 is registered as an ECDSA_HASH160 key.
  This needs an earlier build and this one to answer the same request. The answered-before check
  looks for both forms, so the wallet does not submit it when the earlier key shows on the identity
  read the check uses. The check reserves nothing: two wallets that both read before either update
  lands both pass it.
- An unrecorded ECDSA_SECP256K1 authentication key at HIGH or CRITICAL with an expiry, added by
  another tool, now reads as an App Connect key, as such an ECDSA_HASH160 key did before.

## Follow-ups

- Renew a connection by moving the expiry of its keys later with a key limits update, 14 days at
  a time, in place of a new set of keys for each sign-in. Not decided here.
- The Android wallet registers ECDSA_HASH160 too and needs the same change before protocol
  version 16 activates. Apps work with either wallet meanwhile.
