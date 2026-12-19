# Shielded address published automatically

**Owner:** romchornyi · Step 6 of shielded payments to contacts · testnet only

## Why

Until a DashPay profile names a shielded address, nobody can pay that identity privately: the
payer is told «This contact has not published a shielded address». Step 2 lets the holder publish
the address by hand in My Profile. The product owner's feedback (2026-12-09) is that shielded
payments belong to basic use, and a user should not have to do anything to start receiving them.

## What changed

- **The app publishes the address by itself.** Once Identity Shielded is ready in a session, the
  app reads the active identity's profile again and, when it names no shielded address, writes the
  default address of the identity's Identity Shielded: after DashPay Upgrade, and once for an
  identity that existed before. Every other profile field keeps the value just read; an identity
  with no profile gets one that holds only the address. There is no notice and no PIN or biometric
  check on this path. At most one write per session, through the same store as step 2's Publish
  (ADR «Run the automatic publish in a session auto-publisher that writes through the store»).
- **A removal is kept.** Once a read on this device shows the identity's own address, or another
  address, the device records a mark for that identity and network, and the app never publishes
  for it again: a Remove stays removed, and another address is never replaced. The mark and the
  last known publish state live in UserDefaults scoped by network, wallet and identity, and a wipe
  deletes them; a read or write still running when the wipe happens writes nothing back (ADR
  «Keep the auto-publish mark and the last known state in scoped UserDefaults»).
  After a restore or on another device the address can be published again: an accepted risk.
- **The first Edit Profile save carries the address.** The save that creates the profile writes
  the address in the same change, under the PIN it already asks for, when the network is proved
  to hold the field. An Edit Profile save made while the automatic write runs waits for it instead
  of being refused (ADR «Let Edit Profile wait for an automatic write, and carry the address only
  when it creates the profile»).
- **My Profile waits too.** While the automatic write runs, My Profile says «Updating the
  profile…», then reads the profile once and shows what Platform holds; after 30 s it says
  «Not known yet» with Check again. The automatic write does not start while My Profile is open.
- **Too few credits is told once.** When Platform refuses the write because the identity's credits
  do not cover it, a short message on the current screen says so and points to Top Up and Publish
  in My Profile. Every other outcome is silent and written to the exported log.
- **Simple mode shows the account.** When the last known publish state is «published», Internal
  Transfer in Simple mode offers Identity Shielded as a source, also at zero. An open Internal
  Transfer follows the state as it changes.

## Operational notes

- **Network:** on for testnet only. Mainnet, devnets and local networks run no automatic publish
  and the first Edit Profile save writes no address; step 2's Publish, Remove and Replace work as
  before everywhere. Turning mainnet on is a code change after the owner's decision.
- **Data:** no migration. New UserDefaults keys
  `<base>.v1.<network>.<walletIdHex>.<identityIdHex>`, cleared by a wallet wipe.
- **Rollback:** revert the PR. A published address stays on the profile; the holder removes it in
  My Profile.
- **Security:** the automatic write is signed without the PIN or biometrics; it changes only the
  shielded address of the active identity's own profile to that identity's own address.

## Acceptance criteria

- **AC-01** After DashPay Upgrade on testnet, the new identity's address is published without a question once Identity Shielded is ready; My Profile then shows «Published» and no message appears.
- **AC-02** An identity that existed before, came from an invitation or became the main one later is published the same way, once; one without a registered username waits until it has one.
- **AC-03** The first Edit Profile save creates the profile with the address in one change, when the network is proved to hold it.
- **AC-04** With the device's mark for the identity, nothing is published automatically again, after a Remove included; a wipe deletes the mark.
- **AC-05** Another address, a failed read or a changed wallet, network or identity: nothing is written and nothing replaced.
- **AC-06** A refusal for too few credits shows one short message on the current screen and records the mark.
- **AC-07** An unknown outcome, Identity Shielded not ready or an unproved network shows nothing; at most one attempt per session.
- **AC-08** No active identity, or any network other than testnet, or a network without the field: no automatic publish and no address on the first Edit Profile save.
- **AC-09** In Simple mode, with «published» known, Internal Transfer offers Identity Shielded as a source.
- **AC-10** An Edit Profile save or an open My Profile waits for the automatic write; My Profile shows «Updating the profile…».
- **AC-11** The automatic write changes only the identity's own shielded address, once per session.

## Not in scope

- Identities other than the active one (handled when they become the main one).
- Mainnet until the testnet runs pass.
- Remembering a removal across devices or a restore.
- The per-contact address a contact request may carry (platform#6363).

## Decision log

Three ADRs, Proposed, to be numbered in `docs/adr/` when steps 2 and 4 promote theirs:
the session auto-publisher that writes through the store; the scoped UserDefaults record; Edit
Profile's wait and the address on the first save only.
