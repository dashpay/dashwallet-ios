# Identity Shielded: see and move the identity's shielded balance

**Owner:** romchornyi · Step 1 of shielded payments to contacts

This summary covers the whole feature, which lands in three stacked pull requests: the balance on
More and its session store (#1597), History (#1598), and Internal Transfer (#1599). ADR-0105 to
ADR-0108, ADR-0123 and the transfer rules below (fees, pending, «Syncing» until a transfer's notes are
scanned) arrive with #1598 and #1599.

## Why

A DashPay identity can own a shielded account of its own, separate from the wallet's Shielded
balance; money paid to the identity lands there. The app did not show that account: its balance
was invisible, it could not be moved, and its transfers appeared in History as two unrelated rows.
Later steps (publishing the account's address, paying a contact) build on it.

## What changed

- **More shows the balance.** Next to the active identity's credits, More shows its Identity
  Shielded balance, or «syncing» / «unknown» while it is not read in this session; an unknown
  balance is never shown as 0. One session-scoped store reads it and drops the read on a wipe, a
  network switch or a change of the main identity
  ([ADR-0104](../../adr/0104-hold-identity-shielded-state-in-one-session-scoped-store.md)).
- **Internal Transfer moves it.** Shielded ↔ Identity Shielded in both directions, Max included.
  Identity Shielded is an Internal Transfer endpoint, not a new chain, so it has no Home row and
  stays off Send and Receive; its amount counts in Home's total (AC-18) ([ADR-0105](../../adr/0105-add-identity-shielded-as-a-transfer-endpoint-outside-chainnetwork.md)).
- **The fee shown is the fee paid.** The form, the refusal and the review read the SDK's spend
  plan, and the app sends exactly the reviewed plan
  ([ADR-0106](../../adr/0106-review-and-send-the-sdk-spend-plan.md)). The spend goes through the
  coordinator every Internal Transfer route uses: the PIN or biometric check, the re-check of
  wallet, network and active identity, and one transfer at a time
  ([ADR-0123](../../adr/0123-send-internal-transfer-shielded-spends-through-the-coordinator-with-their-source-account.md)).
- **Pending is the SDK's.** A transfer whose outcome is unknown is shown as pending from the SDK's
  own record of the spend, and the app never sends it again
  ([ADR-0107](../../adr/0107-take-pending-from-the-sdks-reserved-spends.md)).
- **A balance a transfer changed says «Syncing» until its notes are scanned.** After any spend of
  Shielded or Identity Shielded, by any route of the app, the balances it touches show «Syncing»
  (on Home, More and Sync info with the expected balance once it is known; on Internal Transfer and
  Send with no amount), and nothing is planned from them, until
  a shielded sync has found the notes the transfer created for the wallet; the earlier balance is
  never shown. One predicate over the SDK's stored rows decides it, with no time limit
  ([ADR-0107](../../adr/0107-take-pending-from-the-sdks-reserved-spends.md) and
  [ADR-0104](../../adr/0104-hold-identity-shielded-state-in-one-session-scoped-store.md)
  amendments of 2026-12-05).
- **History shows one row per own transfer.** The two activity rows of an own transfer are paired
  by their note commitments when History is read; a payment by someone else never pairs
  ([ADR-0108](../../adr/0108-pair-own-transfer-rows-by-note-commitments-at-read-time.md)).

## Acceptance criteria

- **AC-01** More shows the active identity's credits and its Identity Shielded balance, read in this session, when no transfer is waiting for its notes to be scanned.
- **AC-02** A balance not read yet in this session, or one a settled transfer touches whose notes are not scanned yet, reads «syncing», a failed read «unknown»; an earlier value or 0 is never shown for it.
- **AC-03** An identity registered or recovered in this session shows its balance after the next shielded sync, without a relaunch.
- **AC-04** Without an active identity, More and Internal Transfer show no identity balances.
- **AC-05** After the main identity changes, More and Internal Transfer show the new identity's balances only, with no extra warning.
- **AC-06** The review shows the amount, the fee for the notes this transfer spends and the total; once a sync has scanned the transfer's notes each balance has changed by exactly that, and until then both say «syncing».
- **AC-07** Max moves what one transfer can carry minus its fee, and the review names what stays.
- **AC-08** An amount that does not fit, or an unmovable remainder, is refused before the review with a plain explanation.
- **AC-09** A change of wallet, network, active identity, the reviewed notes or their fee after the review sends nothing and asks for a new review.
- **AC-10** A transfer with an unknown outcome is shown as pending and is never sent again by the app; the balances it touches say «syncing» and nothing is planned from them until a sync settles it and scans its notes.
- **AC-11** An own transfer is one History row «Shielded → Identity Shielded» or the reverse, with the amount and, separately, the fee.
- **AC-12** A payment by someone else is shown as received and never merged into an own transfer.
- **AC-13** A row whose other side is not known to be the wallet's stays a plain row until it is; merged rows stay merged.
- **AC-14** In Simple mode Identity Shielded is offered as a source only when it holds money or is not read yet; in Advanced mode always with an active identity.
- **AC-15** A cancelled or failed PIN or biometric check sends nothing, and the transfer can be confirmed again.
- **AC-16** A transfer rejected for certain shows a plain error, changes no balance, leaves no History row and can be sent again after a new review.
- **AC-17** After any spend of Shielded or Identity Shielded, by any route, the balances it touches say «syncing» everywhere, with nothing planned from them, until a sync has scanned the notes it created for the wallet.
- **AC-18** Home's total adds Identity Shielded: its balance, or its expected balance with «syncing» while a transfer holds it; while it is not read the total says «Known balance». Home has no row for it.

## Not in scope

- Routes to or from Identity Shielded other than Shielded (Core, Platform).
- A Home row for Identity Shielded (it counts in the Home total only).
- The shielded account of an identity that is not the main one on More or in Internal Transfer.
- Publishing the account's address on the profile, and paying a contact.

## Decision log

[0104](../../adr/0104-hold-identity-shielded-state-in-one-session-scoped-store.md),
[0105](../../adr/0105-add-identity-shielded-as-a-transfer-endpoint-outside-chainnetwork.md),
[0106](../../adr/0106-review-and-send-the-sdk-spend-plan.md),
[0107](../../adr/0107-take-pending-from-the-sdks-reserved-spends.md),
[0108](../../adr/0108-pair-own-transfer-rows-by-note-commitments-at-read-time.md),
[0123](../../adr/0123-send-internal-transfer-shielded-spends-through-the-coordinator-with-their-source-account.md).
