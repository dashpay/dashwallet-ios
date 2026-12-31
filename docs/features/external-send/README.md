# Send to an address

**Owner:** romchornyi · Jira MO-1121 · Android counterpart [dash-wallet#1680](https://github.com/dashpay/dash-wallet/pull/1680)

## Why

The Send flow that pays someone outside the wallet predated the new Payments design and paid only
from Core, Shielded and Platform to Core, Shielded and Platform addresses. Identity credits could
not be spent from Send, and nobody could pay to an Identity ID. The new design (Address → Send →
Confirm → Sending, with a Select source sheet) and Android's MO-1121 bring every balance and every
destination type into one flow.

## What changed

This feature lands in layers: #1406 adds the domain model (destination parsing, the pair policy,
amount rules and outcomes), #1407 the services that send over the existing seams, and #1409 the
screens and entry points. Until #1409 merges, every entry point opens the existing Send screens, so
this section describes the flow as it works once all three are in.

- **One flow for every entry point:** the Send menu's address row, Scan Dash QR, the scan button in
  the address field, a balance row's Send (that balance pinned as the source) and a dash: link
  opened by another app or the browser. The username row opens the existing send-to-username flow.
- **Four sources, four destination types.** Core, Shielded, Platform and the Current identity pay
  to a Core address (or a dash: payment request), a Platform address, a Shielded address or an
  Identity ID. The type is judged by the whole address, not its prefix. A Platform address is of one
  of two families, classical (`dash1k…`, `dash1s…`) and post-quantum (`dash1q…`, `dash1m…`), and the
  network credits one of them: the one its proved protocol version says
  ([ADR-0102](../../adr/0102-judge-a-platform-recipients-address-type-by-the-proved-protocol-version.md)).
  One the network does not credit stops on Address with the reason, before the amount, and is checked
  again at Continue and before and after the PIN. Every source and
  destination pair is decided in one pure policy; a pair that cannot pay stays visible in Select
  source with its reason. [ADR-0062](../../adr/0062-decide-every-source-and-destination-pair-in-one-policy.md).
- **A new module over the existing spend paths:** a ViewModel per screen and one executor that
  calls the wallet's existing send, transfer, withdrawal, shield/unshield and identity seams. No
  new way of spending money.
  [ADR-0092](../../adr/0092-build-external-send-as-a-new-module-over-the-existing-spend-seams.md).
- **Fee on Send, prepared fee on Confirm:** Send shows an estimate; Continue prepares the send
  without a prompt, Confirm shows the prepared fee and total, and its Send asks for the PIN (or
  biometrics) for the amount plus the fee, then broadcasts. Every refusal that needs no PIN comes
  before the prompt, on every route, and is the send's outcome with its one log line: the wallet,
  network or Current identity changed, offline, another send running (on Core routes), the amount below the
  route's minimum (one table, `ExternalSendExecutor.routeMinimum`, which Send and its Max read too: Platform's
  minimum output to a Platform address, an identity top-up's and credit transfer's minimum, the withdrawal minimum;
  one that cannot be read lets nothing go), a Max no longer confirmed, an asset-lock route's own checks (a removal reloading the
  wallet, too many inputs), Platform to Shielded's shield capacity, a Shielded Max's sweep and the
  Core to Shielded Max drain's preview, and Continue's pricing again, with its balance and funding
  checks (every route but Core to Core, a Shielded source and that drain): a typed amount now short, or a
  fee above the confirmed one, fails as not sent (a Core to Identity miner fee is not held: it is a
  wallet-wide estimate, dashwallet-ios#1856). Some refusals still come after the prompt:
  those the SDK decides inside the spend (dashpay/platform#7449) and those not asked earlier yet
  (dashwallet-ios#1857). They run in one place (`ExternalSendExecutor.preflight`)
  within 30 seconds; meanwhile Confirm is in progress (Send busy, no Cancel, no swipe), and a close
  of the flow ends them without a prompt. The send runs them all again after the prompt. A
  cancelled or failed prompt sends nothing, releases the prepared send and goes back to Send
  ([ADR-0093](../../adr/0093-ask-for-the-pin-on-the-confirmations-send-for-the-whole-debit.md)). A fee
  that no longer fits sends the holder back to Send. The fee is exact where the send is built
  before Confirm (Core → Core and payment requests) and on a Shielded source, whose spend the SDK
  plans at Continue (`shieldedPlanSpend`: the notes and their pool fee) and runs exactly at Confirm.
  A withdrawal to Core is in what the recipient receives: its Core fee is carried on top
  (`WithdrawalCoreFee`) and Confirm shows the amount exactly, with the Core fee in the fee. The plan
  is made before the PIN. A typed Shielded amount the
  plan refuses goes back to Send, which shows the reason under the amount (balance not enough, an
  earlier payment pending, too many notes, outside a withdrawal's limits after the Core fee, a
  Shielded recovery to finish) and keeps Continue on: the next tap plans again, and an edit or
  another source clears the reason. Continue stays off only for a refusal an app update alone lifts,
  and for a withdrawal whose plan quotes less for the recipient than the amount (a Core link's own
  amount or a typed one: the protocol took more than the Core fee the app carries).
  A send from Platform addresses to Core, Platform or Shielded shows "Up to" the figure the SDK's
  preflight gives for the amount and recipient, and is refused before anything is signed when it
  would keep more; Identity to Platform shows "Up to" the reserve the app keeps, which nothing
  enforces. [ADR-0125](../../adr/0125-hold-a-send-from-platform-addresses-to-the-fee-shown-on-confirm.md).
  Every other route marks it with "~" as an estimate, because Platform meters it while it runs the
  transition.
  [ADR-0043](../../adr/0043-bind-the-fee-where-the-sdk-can-and-mark-the-rest-as-an-estimate.md),
  superseding [ADR-0039](../../adr/0039-estimate-the-fee-on-send-and-recompute-it-on-confirm.md).
- **Four outcomes:** sent; not sent (nothing left the source, Retry returns to Send with the same
  destination, source and amount); in progress (any doubt, no Retry, the sheet closes with a
  "Send in progress" Toast telling the holder not to send it again; the existing recovery usually
  finishes it); lock held (the wallet reports a Core to Shielded payment's money in its tracked asset lock, its
  Platform step not finished: the sheet offers Finish, which resumes that lock, never a new payment; Close leaves it for
  Rebroadcast in the transaction details). When a send closed while it waited ends before the
  "Send in progress" Toast shows, only its outcome shows.
  [ADR-0040](../../adr/0040-report-three-send-outcomes-and-retry-only-when-nothing-left-the-source.md).
  Shielded → Identity is one top-up transition, so it has no half-done outcome of its own.
  [ADR-0044](../../adr/0044-top-up-an-identity-from-shielded-in-one-step.md), superseding ADR-0042.
- **Identity → Shielded stays off** in this release, with its reason, even once the SDK binding
  for it is available: its fee is only known after the payment runs.
  [ADR-0041](../../adr/0041-keep-identity-to-shielded-off-in-this-release.md). The binding itself
  is the feature's second surface, in dashpay/platform.
  [ADR-0036](../../adr/0036-ship-the-ios-screens-and-the-sdk-binding-as-two-surfaces.md).
- **Max** fills the source balance minus the fee on every route; on Identity it also keeps the
  DashPay reserve (the low-credit threshold), so contact requests and profile updates keep working.
  A Shielded Max is the SDK's sweep plan for the route's spend (a withdrawal's capped at Platform's
  largest withdrawal). Continue and the spend send it only while it is still the whole sweep (no
  earlier spend confirming, a fresh sweep plan of the same credits at Continue and of the same notes
  at spend); otherwise Send plans it again. Notes that
  moved between Confirm and the tap are refused by the SDK with nothing reserved: for a Max, Send
  failed says the maximum could not be confirmed and Send plans it again; a typed amount fails with
  nothing sent. The same goes for a Max that Confirm's Send cannot check again: funds short, a
  risen or unreadable fee, or no answer within the preflight's 30 seconds.
- **Callbacks:** a dash: link's `sender` is called back after a payment request only when another
  app opened the link ([ADR-0007](../../adr/0007-call-a-payment-links-sender-back-only-when-another-app-opened-the-link.md)).

## Pairs

| Source ↓ / Destination → | Core address | Platform address | Shielded address | Identity ID |
|---|---|---|---|---|
| Core | send (a payment request: Core only) | asset lock that records its recipients ([dashpay/platform#5930](https://github.com/dashpay/platform/pull/5930)); key-form addresses only (`…1k`, `…1q`), a script-form one is unavailable | shield | own Current identity: top-up; someone else's: top-up through a lock that records the identity ([dashpay/platform#5931](https://github.com/dashpay/platform/pull/5931)) |
| Shielded | unshield to Core (withdrawal) | unshield | shielded transfer | top-up in one step ([ADR-0044](../../adr/0044-top-up-an-identity-from-shielded-in-one-step.md)) |
| Platform | withdrawal | transfer; the classical script form (`…1s`) unavailable | shield | top-up of any existing identity ([ADR-0045](../../adr/0045-add-an-external-identity-top-up-and-a-non-blocking-identity-read-to-the-sdk.md)) |
| Identity | withdrawal | credit transfer | unavailable (ADR-0041) | credit transfer; own Current identity unavailable |

A Platform address of the family the network does not credit is unavailable from every source.

## Acceptance criteria

- **AC-01** A valid Core address and an amount reach Confirm with From, To, network fee and total;
  after Confirm the send shows in progress.
- **AC-01b** When the fee cannot be worked out, Confirm is blocked with a retry, for every source.
- **AC-02** An address that fails its format check or belongs to another network cannot continue.
- **AC-02b** A Platform address the network does not credit cannot continue, typed, pasted, scanned or
  linked: Address says that the network does not support it yet, or no longer accepts it, and which
  prefix to ask for. A post-quantum address while the network's version cannot be read says so and
  offers a retry.
- **AC-03** The clipboard is read only after the holder taps to show it.
- **AC-04** Platform and Shielded addresses (same prefix) are told apart by the whole address.
- **AC-05** Select source lists every source by its icon and name, without balances; picking one
  updates Send.
- **AC-06** An unavailable pair shows in Select source with its reason and cannot be picked.
- **AC-07** Without a Current identity with a username, Identity is not offered.
- **AC-08** Max is the balance minus the fee; a larger amount cannot continue and says the balance
  is not enough. From Platform to Core or to a Platform address the SDK's answer for the amount
  decides and says why, in its own range or reason (as on the old Send), with Try again: it reports a
  balance read that failed the same way as a refusal. An amount to a Platform address above the balance
  on screen, refused without a range, says the balance is not enough. Max there is the most the SDK can
  send, and from Platform to Shielded its shield capacity.
- **AC-09** Max on Identity keeps the DashPay reserve and explains it; a typed amount below the
  reserve is allowed with a warning on Send and Confirm; with nothing above the reserve Max is
  disabled with a note.
- **AC-10** The starting source is the first one with a balance that can pay the destination,
  never Identity.
- **AC-11** DASH and the local currency convert both ways; the send uses the DASH amount.
- **AC-12** Someone else's Identity ID shows the identity (and username) and says the money goes
  to that identity's balance.
- **AC-12b** The holder's own Current identity is a top-up of their credits.
- **AC-13 / AC-13b** An Identity ID that does not exist cannot continue; one that cannot be
  checked says so (not "not found") and offers a retry.
- **AC-14** A balance row's Send pins that source; a pinned source that cannot pay is replaced and
  Send says so.
- **AC-15** A scan detects every destination type; a dash: link with a Core, Platform or Shielded
  address or an Identity ID fills that destination and its amount, scanned, pasted or opened from
  another app alike, and a payment request's amount cannot be changed.
- **AC-16** From Shielded or Platform to Core, Confirm says the payment is not instant: from
  Shielded that it takes some time, from Platform the Processing time notice.
- **AC-17** From Shielded to anything but Shielded, Confirm warns that the amount and destination
  become public.
- **AC-18** Confirm keeps the old Send's wrong-address, processing-time and emptying-Core warnings.
  Platform to Core Max does not claim to withdraw the whole Platform balance: it is the most one
  withdrawal can carry.
- **AC-19** A send that fails before money left the source says why, and Retry returns to Send.
- **AC-20** The username row opens the send-to-username flow as before.

## Screens

Code comments name the screens by these ids.

| Id | Screen | Id | Screen |
|---|---|---|---|
| SCR-01 | Send menu | SCR-07 | Spend authentication (existing) |
| SCR-02 | Address | SCR-08 | Sending |
| SCR-03 | QR scanner (existing) | SCR-09 | Result (existing success views, in-progress Toast) |
| SCR-04 | Send | SCR-10 | Send failed |
| SCR-05 | Select source | SCR-11 | Balance row (existing) |
| SCR-06 | Confirm | SCR-12 | Send to username (existing) |

## Known limits

- **Core → a script-form Platform address is unavailable**: the Core route pays key-form addresses
  only.
- **No fee ceiling for a Core top-up of the Current identity**: the SDK's bound top-up
  (`topUpIdentityWithFunding`) takes no miner-fee ceiling, so its lock can pay more than Confirm
  showed ([dashpay/platform#7893](https://github.com/dashpay/platform/issues/7893)). A payment to
  someone else's identity or Platform address is held to the fee Confirm showed.
- **Right after a seed restore, a Core payment to the wallet's own identity can go as someone else's**:
  until the wallet has found its own identity, Send and the send read no Current identity, so the
  payment goes through the lock that records a recipient, held to the fee Confirm showed. It arrives,
  but History shows it as Sent ([#1861](https://github.com/dashpay/dashwallet-ios/issues/1861)).
- **Coins that turn non-final at Confirm's Send**: a typed Core lock amount whose coins are no longer
  final when Send is tapped on Confirm ends as a plain Send failed, with nothing sent; Continue says the
  funds are still confirming ([#1863](https://github.com/dashpay/dashwallet-ios/issues/1863)).
- **The "still confirming" line stays until the next try**: like "Balance not enough", the line under a
  typed Core lock amount stays until the amount or the source changes or Continue is tapped again,
  even once the coins confirm; Continue stays on and checks again.
- **Without the network's protocol version a Core payment to a Platform address is refused before the
  PIN**, also to a classical one: the rest of the lock goes to the wallet's own address, whose family
  follows from the version. The other sources send to a classical address without it, and a network past
  protocol 16 refuses the payment.
- **A lock held for a classical address when the network reaches protocol 16 cannot be finished**: the
  network credits the address no more. The SDK can credit such a lock back to the wallet
  (`refundUnpayableExternalFunding`), and the app has no screen for that yet
  ([#1844](https://github.com/dashpay/dashwallet-ios/issues/1844)).
- **A Core payment to someone else's identity whose lock records no identity** (a lock rebuilt from
  the chain after a restore) cannot be finished from the app yet: the SDK needs a recipient assigned
  first (`assignTopUpRecipient`), and the app has no screen for that.
- **A second Core payment to a recipient whose earlier lock is unfinished is possible**: Send does not
  refuse a Core payment to someone else's identity or Platform address while an earlier lock to the same
  recipient waits to be finished, so finishing that lock later pays the recipient twice
  ([#1855](https://github.com/dashpay/dashwallet-ios/issues/1855)).
- **History shows the lock amount** of a Core payment to someone else (the amount plus the Platform
  fee reserve), as for a Shielded recipient. For a Platform address the unused reserve returns to the
  holder's own Platform address.
- **The remainder of a Core payment to someone else's Platform address shows as Received** on the
  wallet's own Platform address: the SDK does not say where an address's increase came from
  ([dashpay/platform#7894](https://github.com/dashpay/platform/issues/7894)).
- No progress view while a Core payment locks, and no pending or failed sends in History; deferred
  like on Android.
- The old Send screen (`SendScreenViewController`) has no entry point left: every Send entry opens the new flow,
  and send to a username has its own screen. Removing its code is a follow-up
  ([#1683](https://github.com/dashpay/dashwallet-ios/issues/1683)).
- **NFC** still pays through the old payment processor (`PaymentController` / `DWPaymentProcessor`), not the new
  flow.
- The payment entry held for the unlock (a link opened while locked, a code scanned on the lock screen) has no unit
  tests: `DWAppRootViewController` has no test host. Its rules are in the code: a later link never replaces a held
  entry; a lock-screen scan replaces either kind; a held entry is routed at the unlock and an invitation's notice
  then waits for the next one; a held link is not opened when an invitation brings Home forward at that unlock. A
  held scan has no
  lifetime yet: it opens at the next unlock however late, and keeps a later link out
  ([#1634](https://github.com/dashpay/dashwallet-ios/issues/1634), with one owner of what the unlock shows).
- The root marks the lock decision pending when the app resigns active, and only a decision made while the app is
  active clears it; an outcome shown after a send's screen left waits until then (tested through
  `WalletLifecycleOverlayPresenter`; the root's own calls have no test host).
- An entry that replaces the screen (a link, a held scan, `dashwallet://scanqr`) goes through one router,
  `ExternalSendLauncher.route`: refused while a send runs with nothing dismissed, then every modal is cleared
  (`ModalClearer`), and only once nothing is presented Home shows and Send (or the scanner) opens on the tab bar. A
  newer entry meanwhile replaces it; one routed while the app locked is held for the unlock. A code a screen's own
  scanner reads opens over that screen, and nothing while an entry is routed or another scan still opens.
- While a send runs, a new scan or link opens nothing: it says another payment is in progress and this one was not
  started. Every reader (the scanners, NFC) is refused before it opens, DashConnect codes included: try again once
  it finishes. The lock screen shows nothing about a send: what it reads is held and refused at the unlock. A send whose screen closed meanwhile, or that was
  closed while it waited on the network, shows its outcome as a Toast once the same wallet is unlocked; the
  outcomes waiting are kept in memory only.

## Not in scope

- The send-to-username flow beyond its menu row.
- Advanced Mode gating: iOS shows every source the holder has.

## Test coverage

Unit and component tests cover the pair policy, the parser, the amount rules and the outcome
mapping (#1406), the executor over fakes (#1407), and every screen's ViewModel and the flow (#1409). The Live adapters are tested up to the SDK edge only: building, signing
and broadcasting need a funded wallet and the network, which the unit-test host does not have.
Those paths are checked by hand on a funded testnet wallet.
