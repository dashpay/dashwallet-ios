# 0121 — Sign an app's transition through the SDK, and store it before sending

- **Status:** Proposed
- **Date:** 2026-12-21
- **Deciders:** PastaPastaPasta (ADR author)

## Context

The App Connect DIP (dashpay/dips#181) defines a second verb beside `dashpay://connect`:
`dashpay://sign` hands the wallet one unsigned Platform state transition that the app built and
cannot sign itself, such as a credit transfer, a document that needs a CRITICAL key, or an identity
update that needs the MASTER key. The wallet answered such links with "This link needs a newer
version of the wallet".

Three things are different from a sign-in. The wallet signs bytes it did not build, of any kind.
Signing and the effect on Platform are one step, so an answer that gets lost leaves the wallet not
knowing whether the user's credits moved. And the same link can be opened again at any time.

## Decision drivers

- The user approves what is signed, not a summary that leaves something out.
- A request is never signed a second time while a copy of the first may still land.
- iOS and Android give the same answer to the same request.
- `dashpay://connect` does not change.

## Considered options

1. **The SDK owns the transition, the app owns the request.** The SDK decodes, checks, describes,
   picks the key, signs, sends and reads what an answer means. The app owns the URI, the clock, the
   PIN, the record of what was signed, the sheet and the return link.
2. **The rules in Swift, as for `connect`** ([ADR-0055](0055-keep-the-app-connect-rules-in-swift-until-android-shares-the-platform-wallet.md)).
   Every kind's key requirement and every answer to a broadcast would be written again in Swift and
   in Kotlin. ADR-0055 keeps the rules in Swift while Android does not use the shared wallet; for this
   verb both apps call the same SDK from the start.
3. **Rebuild each supported kind in the wallet from its decoded fields.** The user then signs the
   wallet's own transition, but the wallet has to refuse every kind it does not know, which the DIP
   forbids.

For what outlives a kill between signing and sending:

- a. **Store the signed bytes, then send them.** A record under the hash of the unsigned transition is
  written before the first send, and marked as sent before the bytes are handed over.
- b. **Store only that the request was answered**, as [ADR-0017](0017-answer-an-app-connect-request-at-most-once.md)
  does for a sign-in. After a lost answer the wallet could neither send the request again nor say what
  came of it.

## Decision outcome

**Chosen:** options 1 and a: the SDK owns every rule about the transition, and the app stores the
signed bytes before it sends them and only ever sends those again.

- **Order.** The URI, then the network, then the stored record, then `exp` on the device's clock, then
  whether DashConnect is available on the network (protocol 14), then the SDK's review. The record is looked for once a wallet is known, so a cold start finds it too. The
  network is compared again when the wallet runs and before signing. `exp` is checked again after the
  PIN and once the SDK has signed, before the bytes are stored. It limits signing, not sending bytes that
  are already signed. The SDK gets the key and the hash of the review that was on the sheet, and signs
  nothing else.
- **The record** names the wallet and network it belongs to and is one of three: `signed` (no copy can
  land now), `sent` (one may; set before the bytes are handed over) or `confirmed`. An outcome that
  proves no copy can land and that the app has to build anew (stale, rejected) removes it. Too few
  credits and "not sent" keep the bytes for another try. Only a submission known to be the first is
  passed to the SDK as such. Only the launch of the app that signed the bytes, or was told that nothing
  was sent or that the credits did not suffice, knows that no copy can land: the SDK reports too few
  credits only when every node refused the first copy or a proved block holds it with that error. In a
  later launch the record may come from a backup made before the bytes left.
- **The same link again.** `confirmed` says it is done; `sent` sends the same bytes; `signed` waits for
  the user to try again. A record that does not read stops the request, since it may be a signed copy.
  A refusal (stale, rejected) is kept in memory for the run of the app, for the same wallet and network,
  so the same link shows it and offers no new approval; after a restart Platform decides again.
- **Sending goes through `AppConnectWriteExecutor`** ([ADR-0018](0018-run-app-connect-platform-writes-through-one-executor.md))
  as one more kind of write, with a longer timeout, since the SDK itself waits for the result. An
  answer that comes after the timeout still updates the record. A result can take most of a minute, so
  the sheet may be closed once the signed bytes are stored; sending goes on, and the same link shows
  what came of it. Signing takes the same turn as a
  DashConnect approval or disconnect of the wallet.
- **What the sheet's words do not cover is shown.** The SDK says whether its summary is complete. When
  it is not, the decoded fields are on the sheet, unfolded, and Approve is offered only once their end
  has been on screen.
- **A key that the request turns off** is described from the wallet's own copy of the identity, since the
  transition only has its number. The identity is read from Platform first, as the key may have been added
  or its limits raised on another device. If that fails or the key stays unknown, the request is not offered.
- **Another identity of the wallet** is named, and the user switches to it with a button. Nothing
  switches by itself, and the wallet stays on that identity afterwards. It is named before a missing key
  is: keys are added to the active identity only (ADR-0122). A request for an identity that
  is not in the wallet names both and sends the user back to the app.
- **Approving counts as a payment** under Advanced Security, of what the request spends, its estimated
  fee and the top-up that comes with it. One that spends nothing at the usual fee counts as 0; a fee the
  app raised counts, since it can be 656 times the usual one. A top-up covers part of the same fee, which
  is then counted twice, on the safe side. A High or Critical request takes the
  PIN whatever the settings say, and so does one whose amount the wallet cannot tell. What makes it so
  is what the request does, never the key that signs. A new transfer or CRITICAL key without a contract
  bound is Critical, whatever its budget or expiry: a budget counts credits only, so the key can still
  move tokens, and it can be set to a number that limits nothing. A shield from the identity
  always counts as High, since its recipient is encrypted and the wallet cannot tell its own address.
- **Four kinds are read in the app.** The SDK gives a withdrawal, a transfer to Platform addresses, a
  shield and a change of a key's limits only as decoded text. A small strict reader takes their amounts
  and recipients, and the new limits, from the bytes the SDK has checked. The limits a key has now are
  read from Platform first, and left out when that fails: the request is still offered. The reader
  decides nothing about the request, the decoded fields stay on the sheet, and it goes once the SDK has
  typed fields for them (`TODO(platform-summary-kinds)`).
- **A balance too low is topped up with the same approval.** The sheet compares the balance with the
  amounts and an estimated fee, and offers only the balances that can pay the whole top-up. After one
  prompt the wallet tops the identity up, checks the request again, and signs it unchanged. A top-up
  that failed or whose result is unknown signs nothing. The wallet remembers a top-up that was made for
  a request and not followed by a signature, also across a kill, and never suggests another one for it:
  the balance is read again, and a second top-up is only the user's own choice. One that fails leaves what
  was known of the one before it, and none starts that could not be remembered. One whose result is
  unknown is remembered until the request is confirmed or refused for good, and is named when Platform
  finds the balance too low. When the balance is short of the estimated fee
  alone, no balance is chosen for the user: the request can be approved as it is, and Platform decides.
- **What the request moves is in the Home history** like the wallet's own sends, in the credit-send
  ledger of the external-send redesign (#1501). A row follows the stored record, so a late answer never
  undoes a confirmed one. An own transfer is one row: the arrival is paired with it. The payout of a
  withdrawal is an asset unlock that pays its address the withdrawn amount less at most the Core fee at the
  rate the app chose, and is not announced as a payment received. A transaction of another or unknown kind
  is a payment. A top-up that comes
  with a request is recorded where every identity top-up is.
- **The sheet is its own**, over the tab bar on any tab, and not part of the Connections page: signing
  needs no username and leaves no connection. One request is on screen at a time across both, and an open
  sheet takes no other, whatever became of its own. The first keeps its place also while it is still read
  or waits for the unlock, and its sheet says that another one came. Only a sign-in still being read gives
  way to a newer sign-in opened in the unlocked wallet, as before
  ([ADR-0089](0089-hold-a-login-while-the-username-is-unknown-and-answer-it-once-read.md)).
- **Every scanner opens a request**, and so does a code pasted into an address field; fields for a private
  key or a masternode never do. One read behind the lock screen waits for the unlock. A
  payment that waited for the same unlock keeps the screen, and the wallet says that a request did not open.
- **Going back to the app** follows [ADR-0056](0056-know-no-app-and-ask-before-returning-to-one.md): only
  for a request that came as a link, and only when the user taps the button that names the host. Deny
  answers `declined`, also after a failed try, but never once the key has signed.

## Consequences

**Positive**
- Every kind an identity key can sign works from the first release, described or not, and a new kind
  needs an SDK update alone.
- A kill, a lost connection or a second tap never makes a second signature.
- The key rules and the reading of Platform's answers are written once for both wallets.

**Negative**
- The app cannot be built without an SDK that has the three calls (dashpay/platform#7346).
- A signed transition stays in the wallet's settings until its result is known. It holds nothing secret
  and is what goes on chain, but whoever has it can send it.
- A long request has to be scrolled through before it can be approved.
- The fee in the balance check is the app's estimate: the SDK has one for a shield only. A margin covers it, and Platform
  may still refuse for balance.

**Neutral**
- `dash-st:` stays refused ([ADR-0080](0080-refuse-dash-key-and-dash-st-codes-on-every-network.md)).
- ADR-0055 still holds for `connect`.

## Links

- DIP: dashpay/dips#181, "sign URI", "Return Link", "Transition Signing" and "Status Codes"
- Feature summary: [docs/features/app-connect/README.md](../features/app-connect/README.md)
- Code: `DashWallet/Sources/Models/DashConnect/Sign/`, `DashWallet/Sources/UI/DashConnect/AppSignSheet.swift`
