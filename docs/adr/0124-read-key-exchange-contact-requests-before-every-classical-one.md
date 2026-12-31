# 0124 — Read the contact requests that came through key exchanges before every classical one

- **Status:** Superseded by ADR-0126
- **Date:** 2026-12-28
- **Deciders:** llbartekll (ADR author)

## Context

From protocol 16 DashPay has a second kind of contact request, sent through a key exchange and paid from Shielded. The
app sends and accepts only the classical kind, the `contactRequest` document. The SDK refuses a classical request
between two identities that both hold key exchange keys until the wallet has read, in this process, the requests that
came through key exchanges (`PlatformWalletError.privateContactStoreNotRead`, code 74). Otherwise a classical request
could follow a newer one, and the contact would pass over it.

Every identity the app registers at protocol 16 holds those keys. The background DashPay sync does not read these
requests, so between two such identities every request and every answer would be refused, and trying again would not
help.

The read needs a secure store: the secrets of the wallet's key exchanges are kept encrypted under one random key per
wallet, which the SDK's `KeyExchangeSecretStore` files in the Keychain. The SDK makes that key when the wallet first
opens a request that came through a key exchange, not at every read.

## Decision drivers

- Contact requests keep working at protocol 16, and nothing changes for the user below it.
- No request goes out while the app does not know what the wallet sent before.
- No key material outlives the wallet it belongs to.

## Considered options

1. **Read right before each request and each answer.** One place, always current; costs a read of the network each time
   at protocol 16.
2. **Read in the background after each DashPay sync.** No wait at the tap, but a request can still come before the first
   read ends, so the check at the tap is needed as well.
3. **Move to requests through key exchanges now.** They need a Shielded balance, a choice of route on screen, stored
   exchanges and limits: a feature of its own.

## Decision outcome

**Chosen:** option 1.

- `SwiftDashSDKContactsService.checkClassicalRequest` runs after the PIN and the identity's own keys, and before the
  request or the answer. It reads the requests, then asks the SDK for the route to that contact.
- Below protocol 16 the read answers `protocolVersionNotActive`. The app then asks nothing more and stores nothing.
- Any other failure of the read stops the action, and the screen says that nothing was sent.
- A contact the SDK reaches only through a key exchange gets no classical request. The screen says that a newer version
  of the app is needed.
- Nothing is remembered between two actions.
- The Keychain item `wallet.keyexchange.wrappingkey.<wallet id>` is readable only while the device is unlocked and never
  leaves it. The SDK deletes it with the wallet. The app's own deletion, for a network it has no manager for, deletes it
  too.

## Consequences

- At protocol 16 a request or an answer takes as long as one more read of the network.
- Someone who sends this wallet a request through a key exchange gets no answer from this version of the app. Their
  request is listed in Contacts once it has been read; accepting it says that a newer version of the app is needed.
- Requests through key exchanges will need option 2 beside this check, and this record will then be superseded.

## Links

- https://github.com/dashpay/platform/pull/7788
- [ADR-0102](0102-judge-a-platform-recipients-address-type-by-the-proved-protocol-version.md)
